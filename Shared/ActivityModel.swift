import Foundation
#if canImport(ActivityKit) && os(iOS)
import ActivityKit
#endif

/// A compact snapshot. No URLs, request headers or full error strings enter ActivityKit.
struct TransferAttributes: Codable {
    enum Media: String, Codable, CaseIterable {
        case photo, video, live, mixed

        var label: String {
            switch self {
            case .photo: return tr("图片")
            case .video: return tr("视频")
            case .live: return tr("实况照片")
            case .mixed: return tr("下载")
            }
        }

        func symbol(count: Int) -> String {
            switch self {
            case .photo: return count > 1 ? "photo.stack" : "photo"
            case .video: return "play.rectangle"
            case .live: return "livephoto"
            case .mixed: return "rectangle.stack"
            }
        }
    }
    enum Phase: String, Codable, CaseIterable {
        case running, complete, partial, failed, paused, cancelled

        var label: String {
            switch self {
            case .running: return tr("正在下载")
            case .complete: return tr("下载完成")
            case .partial: return tr("部分完成")
            case .failed: return tr("下载失败")
            case .paused: return tr("已暂停")
            case .cancelled: return tr("已取消")
            }
        }
        var symbol: String {
            switch self {
            case .running: return "arrow.down"
            case .complete: return "checkmark"
            case .partial: return "circle.lefthalf.filled"
            case .failed: return "exclamationmark.triangle"
            case .paused: return "pause"
            case .cancelled: return "xmark"
            }
        }
        var retain: Bool { self == .complete || self == .partial || self == .failed }
    }

    // Only small display strings are shared with the widget. A parsed post
    // can have media the user did not select for download.
    struct Overview: Codable, Hashable {
        var platform: String
        var contents: String
        var groupTitle: String? = nil
    }

    /// Metadata and thumbnail ownership travel together. A transfer ID is local
    /// to this device and never includes a media URL or a signed request.
    struct Current: Codable, Hashable {
        // Keep the localized description for detail views, but never infer
        // retry/connection state by parsing that description in the widget.
        enum Step: String, Codable, CaseIterable {
            case queued, connecting, retry, receiving, processing

            var symbol: String {
                switch self {
                case .queued: return "clock"
                case .connecting: return "network"
                case .retry: return "arrow.clockwise"
                case .receiving: return "arrow.down"
                case .processing: return "tray.and.arrow.down"
                }
            }

            var compact: String {
                switch self {
                case .queued: return tr("排队中")
                case .connecting: return tr("连接中")
                case .retry: return tr("重试中")
                case .receiving: return tr("下载中")
                case .processing: return tr("处理中")
                }
            }
        }

        let id: UUID
        let name: String
        let index: Int
        let media: Media
        let progress: Double?
        let received: Int64?
        let stage: String
        let expected: Int64?
        let step: Step?

        init(id: UUID, name: String, index: Int, media: Media,
             progress: Double?, received: Int64?, stage: String,
             expected: Int64? = nil, step: Step? = nil) {
            self.id = id
            let title = TransferAttributes.fileTitle(name)
            self.name = title.isEmpty ? media.label : title
            self.index = max(1, index)
            self.media = media
            self.progress = progress.flatMap { $0.isFinite ? min(0.99, max(0, $0)) : nil }
            self.received = received.flatMap { $0 > 0 ? $0 : nil }
            self.stage = TransferAttributes.short(stage, maxBytes: 60)
            self.expected = expected.flatMap { $0 > 0 && $0 >= (received ?? 0) ? $0 : nil }
            self.step = step
        }

        var percent: Int? {
            guard let progress, progress.isFinite else { return nil }
            return TransferAttributes.percent(progress)
        }
        var byteLabel: String? { TransferAttributes.byteLabel(received) }
        var expectedLabel: String? { TransferAttributes.byteLabel(expected) }
        var unknownSize: Bool {
            progress == nil && expected == nil && (received ?? 0) > 0 &&
                (step == .receiving || step == nil)
        }
    }

    struct ContentState: Codable, Hashable {
        var progress: Double
        var detail: String
        var total: Int
        var ended: Bool
        // Old activities decode while an update is being installed.
        var result: Phase?
        var completed: Int?
        var finishedAt: Date?
        var removeAt: Date?
        var media: Media?
        var received: Int64?
        var overview: Overview?
        var picture: Data?
        var albumMisses: Int?
        var current: Current?
        var failed: Int?
        var selection: String?
        var resultAction: String?

        // A sideloaded widget may not have an App Group container. Include a
        // small flattened thumbnail without including file paths or URLs.
        // Check actual Base64 and JSON escaping, with room for system keys.
        static let thumbnailLimit = 1820
        static let budget = 3650
        func withThumbnail(_ bytes: Data?, attributes: TransferAttributes) -> Self {
            var value = self
            value.picture = nil
            guard let bytes, !bytes.isEmpty, bytes.count <= Self.thumbnailLimit else {return value}
            value.picture = bytes
            let encoder = JSONEncoder()
            if let header = try? encoder.encode(attributes) {
                func fits(_ state: Self) -> Bool {
                    guard let content = try? encoder.encode(state) else { return false }
                    return header.count + content.count <= Self.budget
                }
                if fits(value) { return value }
                // Keep the real file name, its progress and thumbnail ahead
                // of optional context about the entire parsed post.
                if value.current != nil, value.overview != nil {
                    var lean = value
                    lean.overview = nil
                    if fits(lean) { return lean }
                }
            }
            value.picture = nil
            return value
        }

        var mediaSymbol: String {
            current?.media.symbol(count: 1) ?? (media ?? .mixed).symbol(count: total)
        }
        var byteLabel: String? { TransferAttributes.byteLabel(received) }

        var phase: Phase { result ?? (ended ? (progress >= 1 ? .complete : .partial) : .running) }
        var warning: Bool { (albumMisses ?? 0) > 0 }
        var resultTitle: String {
            guard phase == .complete, warning else { return phase.label }
            return (albumMisses ?? 0) < total ? tr("还有文件未存入相册") : tr("未能存入相册")
        }
        var doneCount: String { fmt("已完成 %ld / %ld 项", completed ?? 0, total) }
        var fraction: Double? {
            guard !ended, progress.isFinite, progress > 0,
                  total > 1 || current == nil || current?.progress != nil else { return nil }
            return min(progress, 0.99)
        }
        var hasAmount: Bool {
            fraction != nil || (received ?? 0) > 0 || (current?.received ?? 0) > 0
        }
        var showsBytes: Bool {
            !ended && ((received ?? 0) > 0 || (current?.received ?? 0) > 0) && (fraction == nil || percent == 0)
        }
        var amountBytes: String? {
            if total == 1, let bytes = current?.byteLabel { return bytes }
            return byteLabel ?? current?.byteLabel
        }
        var percent: Int {
            TransferAttributes.percent(progress, complete: phase == .complete)
        }
        var compact: String {
            switch phase {
            case .running:
                if !hasAmount { return current?.step?.compact ?? tr("连接中") }
                if showsBytes, let label = amountBytes { return label }
                return percent == 0 ? "<1%" : "\(percent)%"
            case .complete: return warning ? tr("未存入相册") : tr("完成")
            case .partial: return "\(completed ?? 0)/\(total)"
            case .failed: return tr("失败")
            case .paused, .cancelled: return phase.label
            }
        }

        /// The minimal view has no space for prose. VoiceOver still conveys
        /// which percentage belongs to the file without reading its name
        /// from a privacy-redacted thumbnail.
        var spokenLabel: String { ended ? resultTitle : current?.stage ?? phase.label }
        var spokenValue: String {
            if ended { return detail == resultTitle ? "" : detail }
            var parts = [String]()
            if hasAmount {
                let amount = showsBytes ? amountBytes.map { fmt("已接收 %@", $0) } ?? compact : compact
                parts.append(total > 1 ? tr("总进度") + " " + amount : amount)
            }
            if total > 1 {
                parts.append(doneCount)
                if let failed, failed > 0 { parts.append(fmt("失败 %ld 项", failed)) }
                if let current {
                    parts.append(fmt("第 %ld 项", current.index))
                    if let value = current.percent, value > 0 {
                        parts.append(tr("当前进度") + " \(value)%")
                    } else if let bytes = current.byteLabel, !showsBytes || bytes != amountBytes {
                        parts.append(fmt("已接收 %@", bytes))
                    }
                }
            }
            if current?.unknownSize == true {
                parts.append(tr("大小未知"))
            } else if total == 1, let expected = current?.expectedLabel {
                if !showsBytes, let bytes = current?.byteLabel { parts.append(fmt("已接收 %@", bytes)) }
                parts.append(tr("文件大小") + " " + expected)
            }
            return parts.joined(separator: " · ")
        }
    }
    var title: String
    var batchID: UUID?

    /// Only stable, local identifiers go in the deep link. Joining an
    /// activity does not transfer ownership of the underlying media URLs.
    func downloadURL(for state: ContentState) -> URL? {
        var url = URLComponents()
        url.scheme = "tide"
        url.host = "downloads"
        var items = [URLQueryItem]()
        if !state.ended, let id = state.current?.id {
            items.append(URLQueryItem(name: "transfer", value: id.uuidString))
        }
        if let batchID {
            items.append(URLQueryItem(name: "activity", value: batchID.uuidString))
        }
        if !items.isEmpty { url.queryItems = items }
        return url.url
    }

    // For some exact percentages (e.g. 29%), multiplication ends up one
    // floating-point step short. Preserve those integers but floor fractions.
    static func percent(_ value: Double, complete: Bool = false) -> Int {
        guard value.isFinite else { return 0 }
        return min(complete ? 100 : 99, Int((max(0, min(1, value)) * 100).nextUp))
    }

    private static func byteLabel(_ bytes: Int64?) -> String? {
        guard let bytes, bytes > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    // Titles are untrusted and also appear in public notifications. Discard
    // the rest of the line after a URL, address or credential marker so a
    // value separated from its key by whitespace cannot leak through.
    private static let privateText = try? NSRegularExpression(
        pattern: #"(?i)(?://|www\.|mailto:|data:|file:|[=@]|%2f%2f|%40|%3d|\.[a-z]{2,}(?:[/?#]|%2f)|(?:^|[^\p{L}\p{N}])(?:bearer|authorization|cookie|password|passcode|(?:access[_-]?|refresh[_-]?)?token|api[_-]?key|secret|sessionid|signature)(?:$|[:：]))"#
    )

    static func short(_ text: String, maxBytes: Int = 240) -> String {
        String(clean(text, maxBytes: maxBytes).prefix(64))
    }

    // Keep a short file number and extension only after filtering the full
    // candidate. Never reattach a suffix from a discarded URL or credential.
    private static func fileTitle(_ text: String) -> String {
        guard text.utf8.prefix(513).count <= 512 else { return short(text, maxBytes: 144) }
        let name = clean(text, maxBytes: 512)
        guard name.utf8.count > 144 || name.count > 64 else { return name }
        let pattern = #"(?i)(?:[ _.-][0-9]{1,6})?\.(?:mp4|mov|m4v|m4a|mp3|jpe?g|png|gif|webp|heic|heif|avif)\z"#
        guard let end = name.range(of: pattern, options: .regularExpression) else {
            return short(name, maxBytes: 144)
        }
        let tail = "…" + name[end]
        let head = short(String(name[..<end.lowerBound]), maxBytes: 144 - tail.utf8.count)
        return String(head.prefix(64 - tail.count)) + tail
    }

    private static func clean(_ text: String, maxBytes: Int) -> String {
        // Bound the input before scanning graphemes. Drop a trailing partial
        // scalar so Chinese or emoji titles never end with a replacement char.
        guard !text.isEmpty, maxBytes > 0 else { return "" }
        var bytes = text.utf8.prefix(maxBytes)
        while String(bytes: bytes, encoding: .utf8) == nil { bytes = bytes.dropLast() }
        let value = String(decoding: bytes, as: UTF8.self)
        let line = value.components(separatedBy: .controlCharacters).joined(separator: " ")
        guard let privateText else { return "" }
        let words = line.split(whereSeparator: \.isWhitespace).prefix { word in
            let value = String(word)
            return privateText.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) == nil
        }
        return words.joined(separator: " ")
    }
}

#if canImport(ActivityKit) && os(iOS)
extension TransferAttributes: ActivityAttributes {}
#endif

enum ActivityTiming {
    static let minutes = [0, 1, 5, 15, 30, 60, 240]
    static let standard = 15
    static let island: Duration = .milliseconds(2400)

    static func retention(_ choice: Int?) -> Int {
        guard let choice, minutes.contains(choice) else { return standard }
        return choice
    }
    static func label(_ minutes: Int) -> String {
        switch minutes {
        case 0: return tr("不保留")
        case 1: return tr("1 分钟")
        case 60: return tr("1 小时")
        case 240: return tr("4 小时")
        default: return fmt("%ld 分钟", minutes)
        }
    }
}

/// Shared by the native Live Activity and the OS-managed continued processing job.
/// Progress never reaches 100 percent until the output file has been committed.
struct ActivityTotals {
    typealias Phase = TransferAttributes.Phase
    private(set) var active = 0, done = 0, failed = 0, paused = 0, cancelled = 0
    private(set) var saved = 0, missing = 0
    private var bytes: Int64 = 0
    private var media: TransferAttributes.Media?
    private var photos = 0, videos = 0, live = 0
    private var failureCode: Int?
    private var sum: Double = 0
    private var firstMessage = ""
    var total: Int { active + done + failed + paused + cancelled }
    var phase: Phase {
        if active > 0 || total == 0 { return .running }
        if done == total { return .complete }
        if done > 0 { return .partial }
        if failed > 0 { return .failed }
        return paused > 0 ? .paused : .cancelled
    }

    mutating func include(_ phase: Phase, progress: Double = 0, received: Int64 = 0,
                          album: Bool = false, savedToPhotos: Bool = false, message: String = "",
                          kind: TransferAttributes.Media = .mixed, issueCode: Int? = nil) {
        guard phase != .partial else { return }
        media = media == nil || media == kind ? kind : .mixed
        switch kind {
        case .photo: photos += 1
        case .video: videos += 1
        case .live: live += 1
        case .mixed: break
        }
        bytes += min(Int64.max - bytes, max(0, received))
        switch phase {
        case .running:
            active += 1
            if active == 1, !message.isEmpty,
               [tr("正在重新连接"), tr("正在排队"), tr("正在读取播放列表…"), tr("备用地址")].contains(message) {
                firstMessage = message
            }
        case .complete:
            done += 1
            if savedToPhotos { saved += 1 } else if album { missing += 1 }
        case .failed:
            failed += 1
            if failed == 1 { failureCode = issueCode }
        case .paused: paused += 1
        case .cancelled: cancelled += 1
        case .partial: return // Aggregate presentation only.
        }
        sum += phase == .complete ? 1 : (progress.isFinite ? min(max(progress, 0), 0.99) : 0)
    }

    private var detail: String {
        if active > 0 {
            if done == 0 && sum < 0.01 * Double(active) {
                if bytes > 0 { return tr("正在下载") }
                return firstMessage.isEmpty ? tr("正在连接") : firstMessage
            }
            return total == 1 ? tr("正在下载") : fmt("%ld 项 · 已完成 %ld", total, done)
        }
        if phase == .complete {
            if missing > 0 {
                return total == 1 ? tr("已保存在下载中") : fmt("%ld 项已下载 · %ld 项未存入相册", done, missing)
            }
            if total == 1 { return saved == 1 ? tr("已存入相册") : tr("已保存在下载中") }
            if saved == total { return fmt("已存入相册 %ld 项", saved) }
            if saved == 0 { return fmt("%ld 项已保存在下载中", done) }
            return fmt("%ld 项已下载 · %ld 项已存入相册", done, saved)
        }
        if total == 1 {
            if failed == 1 { return TransferIssueLabel.reason(for: failureCode) ?? tr("轻点查看下载") }
            return phase.label
        }
        var parts = [String]()
        if done > 0 { parts.append(fmt("完成 %ld 项", done)) }
        if failed > 0 { parts.append(fmt("失败 %ld 项", failed)) }
        if paused > 0 { parts.append(fmt("暂停 %ld 项", paused)) }
        if cancelled > 0 { parts.append(fmt("取消 %ld 项", cancelled)) }
        if missing > 0 { parts.append(fmt("%ld 项未存入相册", missing)) }
        return parts.joined(separator: " · ")
    }

    /// Notification and Live Activity share a single, non-destructive next
    /// step. Never suggest blindly retrying a login or resource size limit.
    private var action: String? {
        if failed > 0 {
            if total == 1 {
                guard let code = failureCode, TransferIssueLabel.reason(for: code) != nil else { return nil }
                switch code {
                case 401, 403, 404, 410, URLError.Code.userAuthenticationRequired.rawValue,
                     URLError.Code.cannotWriteToFile.rawValue, URLError.Code.dataLengthExceedsMaximum.rawValue:
                    return tr("轻点查看下载")
                default: break
                }
            }
            return tr("在下载中重试失败项")
        }
        if missing > 0 { return tr("在下载中重新存入相册") }
        if paused > 0 { return tr("在下载中继续未完成项") }
        return nil
    }

    func snapshot(at date: Date, minutes: Int?) -> TransferAttributes.ContentState {
        let ended = phase != .running
        let keep = phase.retain ? ActivityTiming.retention(minutes) : 0
        let progress = phase == .complete ? 1 : min(0.99, sum / Double(max(total, 1)))
        // Count selected tasks. A source gallery can include many more items
        // and text that the user never requested or saved.
        let selection = ended && photos + live + videos == total
            ? MediaText.summary(photos: photos, live: live, videos: videos) : nil
        return .init(progress: progress, detail: detail, total: total, ended: ended,
                     result: phase, completed: done, finishedAt: ended ? date : nil,
                     removeAt: keep > 0 ? date.addingTimeInterval(Double(keep * 60)) : nil,
                     media: media, received: bytes == 0 ? nil : bytes,
                     albumMisses: missing == 0 ? nil : missing,
                     failed: failed > 0 ? failed : nil, selection: selection,
                     resultAction: ended ? action : nil)
    }
}
