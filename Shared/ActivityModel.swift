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
        let id: UUID
        let name: String
        let index: Int
        let media: Media
        let progress: Double?
        let received: Int64?
        let stage: String

        init(id: UUID, name: String, index: Int, media: Media,
             progress: Double?, received: Int64?, stage: String) {
            self.id = id
            let title = TransferAttributes.short(name, maxBytes: 144)
            self.name = title.isEmpty ? media.label : title
            self.index = max(1, index)
            self.media = media
            self.progress = progress.flatMap { $0.isFinite ? min(0.99, max(0, $0)) : nil }
            self.received = received.flatMap { $0 > 0 ? $0 : nil }
            self.stage = TransferAttributes.short(stage, maxBytes: 60)
        }

        var percent: Int? {
            guard let progress, progress.isFinite else { return nil }
            return Int(min(0.99, max(0, progress)) * 100)
        }
        var byteLabel: String? { TransferAttributes.byteLabel(received) }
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
        var percent: Int {
            guard progress.isFinite else { return 0 }
            return min(phase == .complete ? 100 : 99, Int(max(0, min(1, progress)) * 100))
        }
        var compact: String {
            switch phase {
            case .running:
                if total == 1, let current, current.progress == nil, let label = current.byteLabel {
                    return label
                }
                if percent == 0, let byteLabel { return byteLabel }
                return "\(percent)%"
            case .complete: return tr("完成")
            case .partial: return "\(completed ?? 0)/\(total)"
            case .failed: return tr("失败")
            case .paused: return tr("暂停")
            case .cancelled: return tr("取消")
            }
        }
    }
    var title: String
    var batchID: UUID?

    private static func byteLabel(_ bytes: Int64?) -> String? {
        guard let bytes, bytes > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func short(_ text: String, maxBytes: Int = 240) -> String {
        // Bound the input before scanning graphemes. Drop a trailing partial
        // scalar so Chinese or emoji titles never end with a replacement char.
        guard !text.isEmpty, maxBytes > 0 else { return "" }
        var bytes = text.utf8.prefix(maxBytes)
        while String(bytes: bytes, encoding: .utf8) == nil { bytes = bytes.dropLast() }
        let value = String(decoding: bytes, as: UTF8.self)
        let line = value.components(separatedBy: .controlCharacters).joined(separator: " ")
        let words = line.split(whereSeparator: { $0.isWhitespace })
            .prefix { !$0.contains("://") && !$0.hasPrefix("//") }
        return String(words.joined(separator: " ").prefix(64))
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
                          kind: TransferAttributes.Media = .mixed) {
        guard phase != .partial else { return }
        media = media == nil || media == kind ? kind : .mixed
        bytes += min(Int64.max - bytes, max(0, received))
        switch phase {
        case .running:
            active += 1
            if active == 1 { firstMessage = TransferAttributes.short(message) }
        case .complete:
            done += 1
            if savedToPhotos { saved += 1 } else if album { missing += 1 }
        case .failed: failed += 1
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
                return total == 1 ? tr("已下载，未存入相册") : fmt("%ld 项已下载 · %ld 项未存入相册", done, missing)
            }
            if total == 1 { return saved == 1 ? tr("已存入相册") : tr("已保存在下载中") }
            if saved == total { return fmt("已存入相册 %ld 项", saved) }
            if saved == 0 { return fmt("%ld 项已保存在下载中", done) }
            return fmt("%ld 项已下载 · %ld 项已存入相册", done, saved)
        }
        if total == 1 { return tr("轻点查看下载") }
        var parts = [String]()
        if done > 0 { parts.append(fmt("完成 %ld 项", done)) }
        if failed > 0 { parts.append(fmt("失败 %ld 项", failed)) }
        if paused > 0 { parts.append(fmt("暂停 %ld 项", paused)) }
        if cancelled > 0 { parts.append(fmt("取消 %ld 项", cancelled)) }
        return parts.joined(separator: " · ")
    }
    func snapshot(at date: Date, minutes: Int?) -> TransferAttributes.ContentState {
        let ended = phase != .running
        let keep = phase.retain ? ActivityTiming.retention(minutes) : 0
        let progress = phase == .complete ? 1 : min(0.99, sum / Double(max(total, 1)))
        return .init(progress: progress, detail: detail, total: total, ended: ended,
                     result: phase, completed: done, finishedAt: ended ? date : nil,
                     removeAt: keep > 0 ? date.addingTimeInterval(Double(keep * 60)) : nil,
                     media: media, received: bytes == 0 ? nil : bytes,
                     albumMisses: missing == 0 ? nil : missing)
    }
}
