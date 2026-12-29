import Foundation

/// Native list swipes manage their own open/closed state. Only an explicit
/// Delete tap issues a confirmation, shared by the capsule and the next swipe.
struct RecordSwipeState: Equatable {
    struct Request: Equatable {
        fileprivate let row: String
        fileprivate let issued: TimeInterval
        fileprivate let id = UUID()
    }

    private var pending: Request?

    func request(for key: String) -> Request? {
        pending?.row == key ? pending : nil
    }

    mutating func close(_ key: String? = nil) {
        if let key, pending?.row != key { return }
        pending = nil
    }

    mutating func arm(_ key: String, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        pending = Request(row: key, issued: now)
    }

    /// A closing native action can deliver one last callback. Require the
    /// exact presentation, even when the same row was closed and reopened.
    mutating func confirm(_ request: Request, for key: String,
                          now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard request.row == key, request == pending, now - request.issued >= 0.24 else { return false }
        pending = nil
        return true
    }
}
