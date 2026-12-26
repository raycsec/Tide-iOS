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
        precondition(localResult.resultTitle == tr("未能存入相册"))
        precondition(localResult.detail == tr("已保存在下载中"))
        precondition(localResult.resultAction == tr("在下载中重新存入相册"))
        precondition(localResult.compact != tr("完成"))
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
        try checkReadouts(now: now)
        checkOutcomes(now: now)
        print("PASS: Live Activity phases, retention, Photos fallback, large batch, payload and legacy decoding")
        print("PASS: current file vs. batch progress, unknown sizes, bounded thumbnail and display strings")
        print("PASS: connection, retry, verified totals, accessible counters, private routes and actionable results")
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
        for percent in 0..<100 {
            var integer = batch
            integer.progress = Double(percent) / 100
            precondition(integer.percent == percent && current(integer.progress).percent == percent)
        }
        precondition(batch.current?.media == .photo && batch.media == .mixed && batch.received == 3_375_000)
        precondition(batch.spokenValue.contains("79%") && batch.spokenValue.contains("37%"))
        precondition(batch.spokenValue.contains(batch.doneCount) && !batch.spokenValue.contains(filename))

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
        var several = ActivityTotals()
        several.include(.running, received: 2_000_000)
        several.include(.running, received: 375_000)
        var pooled = several.snapshot(at: now, minutes: nil)
        pooled.current = unknown
        precondition(pooled.spokenValue.contains(pooled.byteLabel!) && pooled.spokenValue.contains(unknown.byteLabel!))
        var early = stream
        early.current = nil
        early.received = nil
        early.progress = 0.005
        precondition(!early.showsBytes && early.compact == "<1%")
        for phase in [Attributes.Phase.cancelled, .paused] {
            var stopped = ActivityTotals()
            stopped.include(phase)
            let summary = stopped.snapshot(at: now, minutes: nil)
            precondition(summary.spokenValue != summary.spokenLabel)
        }
        let hidden = "https://private.invalid/file?token=private"
        precondition(current(0.5, name: "海边散步 " + hidden).name == "海边散步")
        precondition(current(0.5, name: hidden).name == Attributes.Media.photo.label)
        for prefix in [String(repeating: "海滨", count: 39), String(repeating: "Coast ", count: 21)] {
            let first = current(0.5, name: prefix + "_301.mp4").name
            let second = current(0.5, name: prefix + "_302.mp4").name
            precondition(first.hasSuffix("…_301.mp4") && second.hasSuffix("…_302.mp4"))
            precondition(first.count <= 64 && first.utf8.count <= 144 && !first.contains("�"))
            for secret in ["https://private.invalid/", "access_token: ", "token ", "private@"] {
                let label = current(0.5, name: prefix + " " + secret + "private_303.mp4").name
                precondition(!label.contains("303") && !label.contains("private"))
            }
        }
        let excessive = current(0.5, name: String(repeating: "a", count: 512) + "_301.mp4")
        precondition(excessive.name == String(repeating: "a", count: 64))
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

    private static func checkReadouts(now: Date) throws {
        typealias Attributes = TransferAttributes
        typealias File = Attributes.Current
        let item = UUID(), group = UUID()
        let attrs = Attributes(title: "山海.mp4", batchID: group)
        var totals = ActivityTotals()
        totals.include(.running, message: "https://media.invalid/signed?token=private", kind: .video)
        var state = totals.snapshot(at: now, minutes: nil)
        precondition(!state.detail.contains("private"))
        for step in [File.Step.queued, .connecting, .retry] {
            state.current = File(id: item, name: attrs.title, index: 1, media: .video,
                                 progress: nil, received: nil, stage: step.compact, step: step)
            precondition(!state.hasAmount && !state.showsBytes && state.fraction == nil)
            precondition(state.compact == step.compact && state.compact != "0%")
            precondition(state.spokenLabel == step.compact && state.spokenValue.isEmpty)
        }

        func file(_ progress: Double?, _ received: Int64, _ expected: Int64?) -> File {
            File(id: item, name: attrs.title, index: 1, media: .video, progress: progress,
                 received: received, stage: tr("正在下载"), expected: expected, step: .receiving)
        }
        state.received = 900_000
        state.current = file(nil, 900_000, nil)
        state.progress = 0.55 // A completed track cannot determine the length of its sibling.
        precondition(state.current?.unknownSize == true && state.showsBytes && state.fraction == nil)
        precondition(state.compact == state.current?.byteLabel && state.spokenValue.contains(tr("大小未知")))
        precondition(file(0.45, 900_000, -1).expected == nil)
        precondition(file(0.45, 900_000, 899_999).expectedLabel == nil)
        state.current = file(0.45, 900_000, 2_000_000)
        state.progress = 0.45
        precondition(!state.showsBytes && state.compact == "45%" && state.current?.expectedLabel != nil)
        precondition(state.spokenValue.contains(tr("文件大小")) && state.spokenValue.contains("45%"))
        precondition(state.spokenValue.contains(state.current!.byteLabel!) && state.spokenValue.contains(state.current!.expectedLabel!))
        precondition(state.current?.unknownSize == false)
        let payload = try JSONEncoder().encode(state)
        let decoded = try JSONDecoder().decode(Attributes.ContentState.self, from: payload)
        precondition(decoded == state && decoded.current?.expected == 2_000_000)
        var old = try JSONSerialization.jsonObject(with: payload) as! [String: Any]
        var oldFile = old["current"] as! [String: Any]
        oldFile["expected"] = nil
        oldFile["step"] = nil
        old["current"] = oldFile
        let legacy = try JSONDecoder().decode(Attributes.ContentState.self, from: JSONSerialization.data(withJSONObject: old))
        precondition(legacy.current?.expected == nil && legacy.current?.step == nil && legacy.current?.id == item)

        let route = attrs.downloadURL(for: state)?.absoluteString
        precondition(route == "tide://downloads?transfer=\(item.uuidString)&activity=\(group.uuidString)")
        state.ended = true
        precondition(attrs.downloadURL(for: state)?.absoluteString == "tide://downloads?activity=\(group.uuidString)")
        precondition(Attributes(title: "ignored").downloadURL(for: state)?.absoluteString == "tide://downloads")
        for suffix in ["https://cdn.invalid/p", "//cdn.invalid", "xhslink.com/o/a", "cdn.example.org/p?key",
                       "https%3A%2F%2Fcdn.invalid", "file:///private/p", "name@example.org", "Authorization: Bearer key",
                       "access_token = key", "tOkEn:key", "SESSIONID=value", "cookie: hello"] {
            precondition(Attributes.short("山海.mp4 " + suffix) == "山海.mp4", suffix)
        }
        precondition(Attributes.short("\n海风\t03.MOV") == "海风 03.MOV")
    }

    private static func checkOutcomes(now: Date) {
        var selected = ActivityTotals()
        for _ in 0..<3 { selected.include(.complete, album: true, savedToPhotos: true, kind: .photo) }
        let done = selected.snapshot(at: now, minutes: 1)
        precondition(done.selection == MediaText.photos(3) && done.resultTitle == tr("下载完成"))
        precondition(done.detail == fmt("已存入相册 %ld 项", 3) && done.resultAction == nil)
        selected.include(.failed, kind: .video, issueCode: 404)
        selected.include(.complete, album: true, kind: .live)
        let mixed = selected.snapshot(at: now, minutes: 1)
        precondition(mixed.phase == .partial && mixed.warning && mixed.failed == 1 && mixed.completed == 4)
        precondition(mixed.detail.components(separatedBy: fmt("%ld 项未存入相册", 1)).count == 2)
        precondition(mixed.resultAction == tr("在下载中重试失败项"))
        precondition(mixed.selection == MediaText.summary(photos: 3, live: 1, videos: 1))

        for (code, label) in [(401, "需要登录"), (403, "服务器拒绝访问"), (410, "资源不存在或已过期"),
                              (429, "请求过于频繁"), (503, "服务器暂时不可用"), (-1001, "连接超时"),
                              (-1009, "网络未连接"), (-1103, "文件超过大小上限"), (-3003, "写入失败，请检查剩余空间。"),
                              (URLError.Code.cannotDecodeContentData.rawValue, "文件返回不完整。")] {
            var failed = ActivityTotals()
            failed.include(.failed, message: "private.example.org/path", issueCode: code)
            let result = failed.snapshot(at: now, minutes: 1)
            precondition(result.resultTitle == tr("下载失败") && result.detail == tr(label))
            precondition(result.resultAction != nil && result.resultAction != result.detail)
        }
        var generic = ActivityTotals()
        generic.include(.failed, message: "sensitive text")
        let failure = generic.snapshot(at: now, minutes: nil)
        precondition(failure.detail == tr("轻点查看下载") && failure.resultAction == nil)
    }
}
