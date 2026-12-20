import CryptoKit
import Foundation
import Photos

/// Only assets created by Tide and still visible to PhotoKit can match.
/// A history row, a title or the presence of a local file is never evidence.
enum AlbumDuplicates {
    struct Identity: Codable, Equatable {
        let key: String
        let imageVersion: String?

        func matches(_ saved: Identity) -> Bool {
            guard key == saved.key else { return false }
            // A single-source photo often has no format until the download finishes.
            guard let imageVersion, let previous = saved.imageVersion else { return true }
            return imageVersion == previous
        }
    }

    /// Keep content selectors (e.g. id, page, itag, width), discard rotating
    /// signatures and tracking fields. No URL or title is written to PhotoRefs.
    private static let transient: Set<String> = [
        "signature", "sign", "sig", "token", "access_token", "expires", "expire",
        "auth_key", "authkey", "deadline", "wssecret", "wstime", "policy",
        "key-pair-id", "xsec_token", "xsec_source", "x-signature", "x-expires"
    ]
    private static let selectors: Set<String> = [
        "id", "file", "file_id", "video_id", "videoid", "media_id", "asset_id",
        "item_id", "key", "path", "src", "url", "v"
    ]
    private static let mediaExtensions: Set<String> = [
        "jpg", "jpeg", "png", "webp", "gif", "avif", "heic", "heif", "mp4", "mov", "m4v"
    ]
    private static func canonical(_ url: URL, web: Bool = false, ignoreCDNHost: Bool = false) -> String {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        parts.fragment = nil
        parts.host = parts.host?.lowercased()
        let query = parts.queryItems ?? []
        // For a generic endpoint like /download?token=… the opaque value can
        // be the only resource identifier. Hash it rather than merging links.
        let keepToken = web && !mediaExtensions.contains(url.pathExtension.lowercased())
            && !query.contains { selectors.contains($0.name.lowercased()) && $0.value?.isEmpty == false }
        let items = query.filter {
            let name = $0.name.lowercased()
            if keepToken && (name == "token" || name == "access_token") { return true }
            return !transient.contains(name) && !name.hasPrefix("utm_")
                && !name.hasPrefix("x-amz-") && !name.hasPrefix("x-goog-")
        }.sorted { $0.name < $1.name }
        parts.queryItems = items.isEmpty ? nil : items
        if ignoreCDNHost, !parts.path.isEmpty, parts.path != "/" {
            return parts.percentEncodedPath + (parts.percentEncodedQuery.map { "?" + $0 } ?? "")
        }
        return parts.string ?? url.absoluteString
    }

    static func identity(_ item: Resource, site: Site, source: URL?) -> Identity? {
        guard let source, let media = item.urls.first, !source.isFileURL else { return nil }
        let normalized = canonical(source, web: site == .web)
        let work: String
        if site == .web || source.pathComponents.allSatisfy({ $0 == "/" }) {
            work = normalized
        } else {
            work = HistoryItem.identity(site: site, url: URL(string: normalized) ?? source, title: "")
        }
        let kind: Kind = item.kind == .image && !item.motion.isEmpty ? .live : item.kind
        var fields = [site.rawValue, work, kind.rawValue]
        var version: String?
        if kind == .video {
            // The resolver exposes alternate tracks for a single platform video.
            // Web pages can contain several distinct clips at the same resolution.
            if site == .web || (item.w == 0 && item.h == 0) {
                fields.append(canonical(media, web: site == .web))
            }
            fields += [String(item.w), String(item.h), item.fpsLabel, item.codec ?? "",
                       String(item.rate), item.tag]
            if let audio = item.audio.first {
                let sound = item.sounds.first { $0.urls.contains(audio) }
                let itag = URLComponents(url: audio, resolvingAgainstBaseURL: false)?
                    .queryItems?.first { $0.name == "itag" }?.value
                fields.append(sound?.title ?? itag ?? canonical(audio, web: site == .web))
            }
        } else {
            let original = item.photoSource ?? media
            if !item.key.isEmpty {
                fields.append("id:" + item.key)
            } else {
                fields.append("url:" + canonical(original, web: site == .web, ignoreCDNHost: site != .web))
            }
            if let codec = item.codec, !codec.isEmpty, item.w > 0, item.h > 0 {
                version = "\(PhotoVersion.format(codec)):\(item.w)x\(item.h)"
            }
        }
        guard let data = try? JSONEncoder().encode(fields) else { return nil }
        let key = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return Identity(key: key, imageVersion: version)
    }

    /// One lookup for an entire selection. Never ask for additional permissions
    /// here; with limited access an invisible asset must not suppress a download.
    static func matchingIDs(in assets: [Resource], post: Post) async -> Set<UUID> {
        guard !assets.isEmpty, !Task.isCancelled else { return [] }
        let worker = Task.detached(priority: .userInitiated) { () -> Set<UUID> in
            let access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            guard access == .authorized || access == .limited else { return [] }
            var requested = [String: [(UUID, Identity)]]()
            for item in assets {
                guard !Task.isCancelled else { return [] }
                if let identity = Self.identity(item, site: post.site, source: post.source) {
                    requested[identity.key, default: []].append((item.id, identity))
                }
            }
            guard !requested.isEmpty else { return [] }
            var candidates = [String: Set<UUID>]()
            for ref in PhotoIndex.all(matching: Set(requested.keys)) {
                guard let saved = ref.identity, let items = requested[saved.key] else { continue }
                for (id, current) in items where current.matches(saved) {
                    candidates[ref.asset, default: []].insert(id)
                }
            }
            let ids = Array(candidates.keys)
            var matches = Set<UUID>()
            for start in stride(from: 0, to: ids.count, by: 150) {
                guard !Task.isCancelled else { return [] }
                let chunk = Array(ids[start..<min(start + 150, ids.count)])
                let visible = PHAsset.fetchAssets(withLocalIdentifiers: chunk, options: nil)
                for index in 0..<visible.count {
                    let id = visible.object(at: index).localIdentifier
                    if let items = candidates[id] { matches.formUnion(items) }
                }
            }
            guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == access else { return [] }
            return matches
        }
        return await withTaskCancellationHandler {
            let matches = await worker.value
            return Task.isCancelled ? [] : matches
        } onCancel: {
            worker.cancel()
        }
    }
}
