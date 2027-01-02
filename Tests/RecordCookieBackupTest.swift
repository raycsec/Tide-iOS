// Standalone Apple-SDK regression; only synthetic cookie objects, no real jars,
// WebViews, keychain operations, credentials, account requests or disk writes.
import Foundation
import CryptoKit

@MainActor private final class MemoryStores: RecordCookieBackup.Stores {
    typealias B = RecordCookieBackup
    var web: [HTTPCookie] = [], native: [HTTPCookie] = []
    var reads = 0, writes = 0
    var refuse = false
    func read(_ rule: B.Rule) async -> B.Candidates {
        reads += 1
        return .init(web: web.filter { $0.name == rule.name },
                     native: native.filter { $0.name == rule.name })
    }
    func put(_ cookie: HTTPCookie, in jar: B.Jar) async {
        writes += 1
        if refuse { return }
        switch jar { case .web: web.append(cookie); case .native: native.append(cookie) }
    }
}

@main enum RecordCookieBackupTest {
    typealias B = RecordCookieBackup
    static func fixture(_ rule: B.Rule, _ value: String, domain: String? = nil, path: String = "/",
                        name: String? = nil, secure: Bool = true, expires: Date? = Date().addingTimeInterval(3600),
                        httpOnly: Bool = false) -> HTTPCookie {
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: name ?? rule.name, .value: value, .domain: domain ?? rule.domain,
            .path: path, .version: "0"
        ]
        if let expires { properties[.expires] = expires }
        if secure { properties[.secure] = "TRUE" }
        if httpOnly { properties[.init(rawValue: "HttpOnly")] = "TRUE" }
        return HTTPCookie(properties: properties)!
    }
    @MainActor static func main() async throws {
        let context = Data(SHA256.hash(data: Data("fixture non-cookie frames".utf8)))
        let other = Data(SHA256.hash(data: Data("other fixture frames".utf8)))
        let key = SymmetricKey(size: .bits256)
        let origin = MemoryStores(), destination = MemoryStores()
        origin.native = [fixture(.biliQuality, "64")]
        origin.web = [fixture(.youtubeLanguage, "hl=zh-TW")]
        let saved = try await B.capture(context: context, stores: origin) { key }
        let blob = try require(saved)
        try blob.validate()
        precondition(blob.count == 2)
        let encoded = try JSONEncoder().encode(blob)
        let root = try require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        precondition(Set(root.keys) == ["version", "count", "sealed"])
        let copy = try JSONDecoder().decode(B.Blob.self, from: encoded)
        precondition(copy == blob)
        var result = await B.merge(copy, context: context, stores: destination, write: false) { key }
        precondition(result == .init(added: 2, kept: 0, skipped: 0) && destination.writes == 0)
        result = await B.merge(copy, context: context, stores: destination, write: true) { key }
        precondition(result == .init(added: 2, kept: 0, skipped: 0))
        precondition(destination.web.count == 1 && destination.native.count == 1)
        precondition(destination.web[0].value == origin.web[0].value && destination.native[0].value == origin.native[0].value)
        precondition(destination.web[0].domain == origin.web[0].domain && destination.web[0].path == origin.web[0].path)
        precondition(destination.web[0].sameSitePolicy == .sameSiteStrict && destination.web[0].isSecure)
        result = await B.merge(copy, context: context, stores: destination, write: true) { key }
        precondition(result == .init(added: 0, kept: 2, skipped: 0) && destination.writes == 2)

        // A local host-only or unrecognized value wins, even if in the other
        // jar. In particular we don't write through a colliding HTTPOnly cookie.
        let occupied = MemoryStores()
        occupied.web = [fixture(.biliQuality, "existing", domain: "www.bilibili.com", httpOnly: true)]
        occupied.native = [fixture(.youtubeLanguage, "local")]
        result = await B.merge(copy, context: context, stores: occupied, write: true) { key }
        precondition(result.kept == 2 && occupied.writes == 0)
        let empty = MemoryStores()
        result = await B.merge(copy, context: other, stores: empty, write: true) { key }
        precondition(result.issue == .unavailable && result.skipped == 2)
        result = await B.merge(copy, context: context, stores: empty, write: true) { SymmetricKey(size: .bits256) }
        precondition(result.issue == .unavailable && result.skipped == 2)
        result = await B.merge(copy, context: context, stores: empty, write: true) { throw B.Issue.unavailable }
        precondition(result.issue == .unavailable && result.skipped == 2)
        var bytes = copy.sealed
        bytes[0] ^= 1
        result = await B.merge(.init(version: 1, count: 2, sealed: bytes), context: context, stores: empty, write: true) { key }
        precondition(result.issue == .unavailable && result.skipped == 2)
        for invalid in [B.Blob(version: 1, count: Int.max, sealed: bytes),
                        .init(version: 7, count: 2, sealed: bytes), .init(version: 1, count: 2, sealed: Data())] {
            result = await B.merge(invalid, context: context, stores: empty, write: true) {
                preconditionFailure("invalid framing must not query the key")
            }
            precondition(result.issue == .invalid)
        }
        precondition(empty.writes == 0 && empty.reads == 0)
        result = await B.merge(copy, context: context, stores: empty, write: true,
                               now: { Date().addingTimeInterval(2 * 86400) }) { key }
        precondition(result.issue == nil && result.skipped == 2 && empty.writes == 0)
        empty.refuse = true
        result = await B.merge(copy, context: context, stores: empty, write: true) { key }
        precondition(result.issue == .writeFailed && result.skipped == 2 && result.added == 0)

        for unsuitable in [
            fixture(.youtubeLanguage, "hl=en&x=1"), fixture(.youtubeLanguage, "hl=en", domain: "www.youtube.com"),
            fixture(.youtubeLanguage, "hl=en", domain: ".youtube.com.invalid"),
            fixture(.biliQuality, "64", name: "SESSDATA"), fixture(.biliQuality, "64", httpOnly: true),
            fixture(.biliQuality, "64", path: "/player"), fixture(.biliQuality, "777"),
            fixture(.biliQuality, "64", secure: false), fixture(.biliQuality, "64", expires: nil),
            fixture(.biliQuality, "64", expires: Date(timeIntervalSince1970: 1))
        ] {
            let only = MemoryStores()
            only.web = [unsuitable]
            let value = try await B.capture(context: context, stores: only) {
                preconditionFailure("must not request a key for an ineligible cookie")
            }
            precondition(value == nil)
        }
        print("cookie preferences: bounded synthetic capture, merge, refusal and integrity checks passed")
    }
    enum TestFailure: Error { case missing }
    private static func require<T>(_ value: T?) throws -> T {
        guard let value else { throw TestFailure.missing }
        return value
    }
}
