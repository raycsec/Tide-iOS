import Foundation

/// Optional, device-bound SITE PREFERENCES, not a browser session export.
enum RecordCookieBackup {
    // Fixed on-disk limits for this schema. Add a new version to widen them.
    static let maximumPreferences = 2
    static let encodedRowWidth = 11
    enum Issue: Error, Equatable, Sendable { case invalid, unavailable, writeFailed, cancelled }
    struct Outcome: Equatable, Sendable {
        var added = 0, kept = 0, skipped = 0
        var issue: Issue? = nil
    }

    // The only plaintext fields are the format and the number of preferences.
    // A fixed-width ciphertext discloses no name, host, value or expiry.
    struct Blob: Codable, Equatable, Sendable {
        let version: Int
        let count: Int
        let sealed: Data

        func validate() throws {
            guard version == 1, (1...maximumPreferences).contains(count),
                  sealed.count == 12 + count * encodedRowWidth + 16 else { throw Issue.invalid }
        }
    }
}
