import Foundation
import CoreFoundation
import CryptoKit
import Security
import WebKit

extension RecordCookieBackup {
    // These tables and indices are wire-format v1. Never reorder/reuse indices.
    // No entry accepts a caller-supplied host, name, path or unbounded string.
    enum Rule: UInt8, CaseIterable, Sendable {
        case biliQuality = 1, youtubeLanguage = 2
        var url: URL {
            switch self {
            case .biliQuality: return URL(string: "https://www.bilibili.com/")!
            case .youtubeLanguage: return URL(string: "https://www.youtube.com/")!
            }
        }
        var domain: String { self == .biliQuality ? ".bilibili.com" : ".youtube.com" }
        var name: String { self == .biliQuality ? "CURRENT_QUALITY" : "PREF" }
        var values: [String] {
            switch self {
            case .biliQuality: return ["16", "32", "64", "80"]
            case .youtubeLanguage: return ["hl=en", "hl=zh-CN", "hl=zh-TW"]
            }
        }
    }
    enum Jar: UInt8, Sendable { case native = 1, web = 2 }
    struct Candidates {
        var web: [HTTPCookie]
        var native: [HTTPCookie]
        var occupied: Bool { !web.isEmpty || !native.isEmpty }
        subscript(jar: Jar) -> [HTTPCookie] { jar == .web ? web : native }
    }

    @MainActor protocol Stores {
        // Return cookies bearing this name applicable to this first-party URL,
        // including host-only/HTTPOnly/otherwise-ineligible *local conflicts*.
        func read(_ rule: Rule) async -> Candidates
        func put(_ cookie: HTTPCookie, in jar: Jar) async
    }

    @available(iOS 27, macOS 27, *)
    @MainActor private struct AppStores: Stores {
        private var web: WKHTTPCookieStore { WKWebsiteDataStore.default().httpCookieStore }
        private var native: HTTPCookieStorage { .shared }
        func read(_ rule: Rule) async -> Candidates {
            // Never enumerate Safari, an ephemeral data store, or unrelated sites.
            // Two candidates in one jar already mean "ambiguous; don't capture".
            let w = await web.cookies(for: rule.url)
            let n = native.cookies(for: rule.url) ?? []
            return Candidates(web: Array(w.lazy.filter { $0.name == rule.name }.prefix(2)),
                              native: Array(n.lazy.filter { $0.name == rule.name }.prefix(2)))
        }
        func put(_ cookie: HTTPCookie, in jar: Jar) async {
            switch jar {
            case .native: native.setCookie(cookie)
            case .web: await web.setCookie(cookie)
            }
        }
    }

    private struct Row {
        static let width = RecordCookieBackup.encodedRowWidth
        let rule: Rule
        let jar: Jar
        let choice: UInt8
        let expires: UInt64

        static func pick(_ c: HTTPCookie, rule: Rule, jar: Jar, now: Date) -> Row? {
            guard scopeFailure(c, rule: rule, now: now) == nil,
                  let date = c.expiresDate, let props = c.properties,
                  let index = rule.values.firstIndex(of: c.value) else { return nil }
            guard inactiveExtrasOnly(props, rule: rule, index: index, expiry: date) else { return nil }
            // Round down, never extend a site's actual deadline.
            let expiry = min(date.timeIntervalSince1970, now.timeIntervalSince1970 + 400 * 86400)
            guard expiry.rounded(.down) > now.timeIntervalSince1970 else { return nil }
            return Row(rule: rule, jar: jar, choice: UInt8(index), expires: UInt64(expiry))
        }

        // Only enum-like reason labels are used by the synthetic test harness.
        // Check all authorization/scope/persistence characteristics before value.
        static func scopeFailure(_ c: HTTPCookie, rule: Rule, now: Date) -> String? {
            guard c.name == rule.name else { return "name" }
            guard c.domain == rule.domain else { return "exact-dotted-domain" }
            guard c.path == "/" else { return "path" }
            guard c.version == 0 else { return "version" }
            guard c.isSecure else { return "secure" }
            guard !c.isHTTPOnly else { return "httponly" }
            guard !c.isSessionOnly else { return "session" }
            guard c.portList == nil else { return "port" }
            guard let date = c.expiresDate, date > now,
                  (1...253_402_300_799).contains(date.timeIntervalSince1970) else { return "expiry" }
            guard c.properties != nil else { return "properties" }
            guard c.value.utf8.count <= 8, rule.values.contains(c.value) else { return "preference-choice" }
            return nil
        }

        // Foundation's public properties round-trip, but do not promise a fixed
        // key set on every OS. The envelope contains only the two fixed preference
        // enums, never raw dictionary entries. Do not discard a site's restriction.
        static let supported: Set<HTTPCookiePropertyKey> = [
            .name, .value, .domain, .path, .secure, .version, .expires, .maximumAge,
            .originURL, .discard, .sameSitePolicy, .init(rawValue: "Created"),
            .init(rawValue: "HttpOnly"), .init(rawValue: "SessionOnly")
        ]

        private static func reference(rule: Rule, index: Int, expiry: Date) -> HTTPCookie? {
            HTTPCookie(properties: [.name: rule.name, .domain: rule.domain, .path: "/",
                .value: rule.values[index], .version: "0", .secure: "TRUE", .expires: expiry])
        }

        static func inactiveExtrasOnly(_ props: [HTTPCookiePropertyKey: Any], rule: Rule,
                                       index: Int, expiry: Date) -> Bool {
            let extra = Set(props.keys).subtracting(supported)
            if extra.isEmpty { return true }
            // A materialized SDK flag is acceptable only if the SDK itself
            // emits it for a freshly built, unrestricted fixed preference and
            // its scalar type and *inactive* value match exactly. A caller's
            // arbitrary extra key/value, a partition ID, nonzero timestamp,
            // active provenance flag or other opaque object never qualifies.
            // No private API or private key names are assumed here.
            guard rule.values.indices.contains(index),
                  let baseline = reference(rule: rule, index: index, expiry: expiry)?.properties,
                  extra == Set(baseline.keys).subtracting(supported) else { return false }
            return extra.allSatisfy { key in
                guard let candidate = props[key], let standard = baseline[key] else { return false }
                return sameInactiveScalar(candidate, standard)
            }
        }

        private static func sameInactiveScalar(_ a: Any, _ b: Any) -> Bool {
            if type(of: a) == type(of: b), let x = a as? String, let y = b as? String {
                return x == y && ["", "0", "false", "FALSE"].contains(x)
            }
            if let x = a as? NSNumber, let y = b as? NSNumber {
                // CFBoolean(false), integer 0 and float 0 are not aliases.
                return CFGetTypeID(x) == CFGetTypeID(y) &&
                    String(cString: x.objCType) == String(cString: y.objCType) &&
                    x.compare(0) == .orderedSame && y.compare(0) == .orderedSame
            }
            return a is NSNull && b is NSNull
        }
        func cookie(now: Date) -> HTTPCookie? {
            guard expires > 0, Double(expires) > now.timeIntervalSince1970,
                  Int(choice) < rule.values.count else { return nil }
            let date = Date(timeIntervalSince1970: Double(expires))
            guard let cookie = HTTPCookie(properties: [
                .domain: rule.domain, .path: "/", .name: rule.name, .value: rule.values[Int(choice)],
                .version: "0", .secure: "TRUE", .expires: date, .sameSitePolicy: HTTPCookieStringPolicy.sameSiteStrict.rawValue
            ]), cookie.isSecure, !cookie.isHTTPOnly, !cookie.isSessionOnly, cookie.portList == nil,
               cookie.domain == rule.domain, cookie.path == "/", cookie.name == rule.name,
               cookie.value == rule.values[Int(choice)], cookie.expiresDate == date,
               cookie.sameSitePolicy == .sameSiteStrict else { return nil }
            return cookie
        }

        func encode(into data: inout Data) {
            data.append(contentsOf: [rule.rawValue, jar.rawValue, choice])
            var timestamp = expires.bigEndian
            withUnsafeBytes(of: &timestamp) { data.append(contentsOf: $0) }
        }
    }

    #if TIDE_SYNTHETIC_COOKIE_CHECK
    // Not built into the app. Tests only call this on in-memory synthetic
    // fixtures. No actual cookie attributes, names, sites or values are logged.
    static func fixtureVerdict(_ c: HTTPCookie, rule: Rule, now: Date) -> String {
        if let reason = Row.scopeFailure(c, rule: rule, now: now) { return "scope:" + reason }
        guard let props = c.properties, let date = c.expiresDate,
              let idx = rule.values.firstIndex(of: c.value) else { return "invariant" }
        let extras = Set(props.keys).subtracting(Row.supported)
        let keys = extras.map { String($0.rawValue.prefix(64)) }.sorted().joined(separator: ",")
        let verdict = Row.inactiveExtrasOnly(props, rule: rule, index: idx, expiry: date) ? "accept" : "reject"
        return "legacy-extra-count=\(extras.count),sdk-extra-keys=[\(keys)],candidate=\(verdict)"
    }
    static func fixtureMetadataAccepted(_ props: [HTTPCookiePropertyKey: Any],
                                        rule: Rule, expiry: Date) -> Bool {
        Row.inactiveExtrasOnly(props, rule: rule, index: 0, expiry: expiry)
    }
    #endif

    // Only the app's own, nonsynchronizable, unlock-required key. The import
    // path is read-only even on missing item, access denial or corrupt key.
    private actor KeyRing {
        static let shared = KeyRing()
        func key(create: Bool) throws -> SymmetricKey {
            let item: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "app.raysec.tide.record-site-preferences.v1",
                kSecAttrAccount as String: "aes-256",
                kSecAttrSynchronizable as String: false,
                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            ]
            var query = item
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var object: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &object)
            if status == errSecSuccess {
                guard let bytes = object as? Data, bytes.count == 32 else { throw Issue.unavailable }
                return SymmetricKey(data: bytes)
            }
            guard create && status == errSecItemNotFound else { throw Issue.unavailable }
            let key = SymmetricKey(size: .bits256)
            var values = item
            values[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
            switch SecItemAdd(values as CFDictionary, nil) {
            case errSecSuccess: return key
            case errSecDuplicateItem: return try self.key(create: false)
            default: throw Issue.unavailable
            }
        }
    }

    private static func aad(_ context: Data, count: Int) throws -> Data {
        // The caller supplies SHA256 of the exact history/download frames.
        guard context.count == 32, (1...Rule.allCases.count).contains(count) else { throw Issue.invalid }
        var data = Data("app.raysec.tide.record-site-preferences/v1\u{0}".utf8)
        data.append(UInt8(count))
        data.append(context)
        return data
    }

    @available(iOS 27, macOS 27, *)
    @MainActor static func capture(context: Data) async throws -> Blob? {
        try await capture(context: context, stores: AppStores()) { try await KeyRing.shared.key(create: true) }
    }
    @MainActor static func capture(context: Data, stores: any Stores,
                                   now: () -> Date = Date.init, key: () async throws -> SymmetricKey) async throws -> Blob? {
        guard context.count == 32 else { throw Issue.invalid }
        var rows = [Row]()
        for rule in Rule.allCases {
            let c = await stores.read(rule)
            try Task.checkCancellation()
            guard c.web.count <= 1, c.native.count <= 1 else { continue }
            let timestamp = now()
            let web = c.web.first.flatMap { Row.pick($0, rule: rule, jar: .web, now: timestamp) }
            let native = c.native.first.flatMap { Row.pick($0, rule: rule, jar: .native, now: timestamp) }
            guard c.web.isEmpty || web != nil, c.native.isEmpty || native != nil else { continue }
            // Mirrored preferences are counted once. Prefer the authoritative
            // WebKit source; never manufacture a copy in a different store.
            if let web, let native, web.choice != native.choice { continue }
            if let row = web ?? native { rows.append(row) }
        }
        guard !rows.isEmpty else { return nil } // no key creation for an empty section
        let secret = try await key()
        try Task.checkCancellation()
        var plain = Data()
        for row in rows { row.encode(into: &plain) }
        let box = try AES.GCM.seal(plain, using: secret, authenticating: aad(context, count: rows.count))
        guard let bytes = box.combined else { throw Issue.unavailable }
        return Blob(version: 1, count: rows.count, sealed: bytes)
    }

    private static func open(_ blob: Blob, context: Data, key: SymmetricKey) throws -> [Row] {
        let auth = try aad(context, count: blob.count)
        let plain: Data
        do { plain = try AES.GCM.open(AES.GCM.SealedBox(combined: blob.sealed), using: key, authenticating: auth) }
        catch { throw Issue.unavailable } // foreign key, wrong record context or modified ciphertext
        let bytes = Array(plain)
        guard bytes.count == blob.count * Row.width else { throw Issue.invalid }
        var seen = Set<Rule>(), rows = [Row]()
        for i in stride(from: 0, to: bytes.count, by: Row.width) {
            guard let rule = Rule(rawValue: bytes[i]), seen.insert(rule).inserted,
                  let jar = Jar(rawValue: bytes[i+1]), Int(bytes[i+2]) < rule.values.count else { throw Issue.invalid }
            let expiry = bytes[(i+3)..<(i+Row.width)].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            guard (1...253_402_300_799).contains(expiry) else { throw Issue.invalid }
            rows.append(Row(rule: rule, jar: jar, choice: bytes[i+2], expires: expiry))
        }
        return rows
    }

    @available(iOS 27, macOS 27, *)
    @MainActor static func preflight(_ blob: Blob, context: Data) async -> Outcome {
        await merge(blob, context: context, stores: AppStores(), write: false) { try await KeyRing.shared.key(create: false) }
    }
    @available(iOS 27, macOS 27, *)
    @MainActor static func restore(_ blob: Blob, context: Data) async -> Outcome {
        await merge(blob, context: context, stores: AppStores(), write: true) { try await KeyRing.shared.key(create: false) }
    }

    @MainActor static func merge(_ blob: Blob, context: Data, stores: any Stores,
                                 write: Bool, now: () -> Date = Date.init, key: () async throws -> SymmetricKey) async -> Outcome {
        var result = Outcome()
        do {
            try blob.validate()
            guard context.count == 32 else { throw Issue.invalid }
            try Task.checkCancellation()
            let secret = try await key()
            let rows = try open(blob, context: context, key: secret)
            // Authenticate and validate EVERY row before touching either jar.
            // No attempt to undo a successful insert: a later website edit
            // would otherwise be deleted. The operation is idempotent.
            for row in rows {
                try Task.checkCancellation()
                let local = await stores.read(row.rule)
                try Task.checkCancellation()
                let instant = now()
                guard Double(row.expires) > instant.timeIntervalSince1970 else { result.skipped += 1; continue }
                guard let cookie = row.cookie(now: instant) else {
                    result.issue = .writeFailed; result.skipped += 1; continue
                }
                guard !local.occupied else { result.kept += 1; continue }
                if write {
                    // Neither cookie API offers atomic compare-and-insert.
                    // Check again at commit (do not trust preflight results).
                    await stores.put(cookie, in: row.jar)
                    let after = await stores.read(row.rule)
                    guard after[row.jar].contains(where: {
                        $0.name == cookie.name && $0.domain == cookie.domain && $0.path == cookie.path &&
                        $0.isSecure && !$0.isHTTPOnly && !$0.isSessionOnly && $0.portList == nil &&
                        $0.sameSitePolicy == .sameSiteStrict &&
                        $0.expiresDate.map({ $0 > now() && $0.timeIntervalSince1970 <= Double(row.expires) }) == true &&
                        $0.value == cookie.value
                    }) else { result.issue = .writeFailed; result.skipped += 1; continue }
                }
                result.added += 1
            }
        } catch {
            result.issue = error is CancellationError ? .cancelled : ((error as? Issue) ?? .unavailable)
            let bounded = min(max(blob.count, 0), Rule.allCases.count)
            result.skipped = max(0, bounded - result.added - result.kept)
        }
        return result
    }
}
