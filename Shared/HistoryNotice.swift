import Foundation

/// One dismissible message shared by the app and the share extension.
/// Store only a reason code, never an item title, path or source URL.
enum HistoryNotice: String, Sendable {
    case full, favorite, snapshot, unreadable, space, partialRead, removal, busy
    // Builds through 65 stored the same indefinite code for every index
    // failure. Only that legacy code can be retired by a writer check.
    case legacyRecord = "record"
    case record = "record.v2"

    static let key = "history.lastSaveIssue.v1"
    private static let lock = NSRecursiveLock()

    static var current: Self? {
        guard let code = Space.defaults.object(forKey: key) as? String else { return nil }
        return Self(rawValue: code)
    }

    // Localize at display time so switching languages updates the message.
    var message: String {
        switch self {
        case .full: return "历史写入达到安全上限，请稍后重试或分批处理。"
        case .legacyRecord: return "历史记录未能更新，请稍后重试。"
        case .record: return "上次未能保存历史记录，请重新解析链接。"
        case .busy: return "历史记录正被占用，上次保存未完成，请重新解析链接。"
        case .removal: return "历史记录未能删除，请重试。"
        case .favorite: return "收藏更改未能保存，请重试。"
        case .snapshot: return "作品详情未能保存，下次打开时可能需要重新解析。"
        case .partialRead: return "部分历史记录暂时无法读取，原记录已保留。"
        case .unreadable: return "暂时无法读取历史记录，请稍后重试。"
        case .space: return "历史更改未能保存，请检查设备剩余空间。"
        }
    }

    func report() {
        Self.lock.withLock {
            let previous = Self.current
            guard previous != self else { return }
            // An asynchronous preview failure cannot explain or replace a
            // more important failure to save the history or a favorite.
            if (self == .snapshot || self == .partialRead) && previous != nil { return }
            Space.defaults.set(rawValue, forKey: Self.key)
        }
    }

    // A successful read, a skipped write or a favorite change cannot
    // acknowledge a failed insertion. Call only after SQLite committed.
    static func didSaveRecord() {
        lock.withLock {
            switch current {
            case .record, .busy, .legacyRecord: Space.defaults.removeObject(forKey: key)
            default: break
            }
        }
    }

    static func dismiss(_ displayed: Self? = nil) {
        lock.withLock {
            guard let value = current, displayed == nil || value == displayed else { return }
            Space.defaults.removeObject(forKey: key)
        }
    }
}
