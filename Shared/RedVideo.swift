import Foundation

/// Keep the rendition in the existing tag used by history, album matching and
/// batch deduplication. A playback copy must never satisfy an original request.
enum RedVideo {
    enum Source: String {
        case original = "平台原片"
        case cast = "投屏视频"
        case playback = "平台转码"
    }

    // Both the mobile and desktop pages can embed a second JSON document.
    private static func object(_ value: Any?) -> Object {
        if let value = value as? Object { return value }
        guard let text = value as? String, !text.isEmpty else { return [:] }
        return PageJSON.decode(text) as? Object ?? [:]
    }

    private static func marked(_ row: Object) -> Bool {
        let type = row.firstText("streamType", "stream_type")
        let name = row.firstText("streamDesc", "stream_desc").uppercased()
        if type == "259" || type == "309" || name.contains("MINI_APP_259") ||
            name.contains("MINI_APP_309") { return true }
        return MediaWatermark.flagged(row)
    }

    /// Some backup URLs refer to the mini-app export even on a playback row.
    static func marked(_ url: URL) -> Bool {
        let path = url.path.lowercased()
        if path.contains("/stream/1/110/259/") || path.contains("/stream/1/110/309/") { return true }
        return MediaWatermark.flagged(url)
    }

    private static func original(_ fields: [Object]) -> URL? {
        for field in fields where !field.isEmpty && !field.protectedMedia && !marked(field) {
            for key in ["originVideoUrl", "origin_video_url", "originalVideoUrl", "original_video_url"] {
                guard let url = field.str(key).address, let host = url.host?.lowercased(),
                      ["xhscdn.com", "rednotecdn.com", "xiaohongshu.com", "rednote.com"].contains(where: {
                          host == $0 || host.hasSuffix("." + $0)
                      }), !marked(url), WebLink.accepts(url, as: .video), WebLink.stream(url) == nil else { continue }
                return url
            }
            let key = field.firstText("originVideoKey", "origin_video_key")
            guard !key.isEmpty, key.utf8.count <= 1024, !key.hasPrefix("/"), !key.contains(".."),
                  !key.one(#"^([a-zA-Z0-9_./~-]+)$"#).isEmpty,
                  let url = ("https://sns-video-bd.xhscdn.com/" + key).address,
                  !marked(url), WebLink.accepts(url, as: .video), WebLink.stream(url) == nil else { continue }
            return url
        }
        return nil
    }

    private static func resource(_ row: Object, links: [URL], cover: URL?, source: Source) -> Resource {
        let rate = Int(row.firstText("videoBitrate", "video_bitrate", "avgBitrate", "avg_bitrate", "bitrate")) ?? 0
        return Resource(kind: .video, urls: links, preview: cover, w: row.num("width"), h: row.num("height"),
                        rate: max(0, rate), fps: row.frames, codec: row.encoding, tag: source.rawValue)
    }

    static func collect(_ movie: Object, into post: inout Post) {
        guard !movie.isEmpty, !movie.protectedMedia else { return }
        let v2 = object(movie["mediaV2"] ?? movie["media_v2"])
        let media = movie.obj("media")
        let containers = [v2, media, movie].filter { !$0.isEmpty }
        guard !containers.contains(where: {
            $0.protectedMedia || $0.obj("video").protectedMedia || $0.obj("stream").protectedMedia
        }) else { return }

        let metadata = containers.map { $0.obj("video") }.filter { !$0.isEmpty }
        let rows = PlatformMedia.streams(movie) + (v2.isEmpty ? [] : PlatformMedia.streams(v2))
        let cover = post.cover
        var used = Set<URL>()
        // A duplicate in the other metadata version may omit the watermark
        // flag. Reject a positively identified export in both versions.
        let exports = Set(rows.filter(marked).flatMap { PlatformMedia.videoURLs($0, includeFlagged: true) })
        var blocked = !exports.isEmpty
        // The dimensions of a player stream describe that transcode only.
        // Never mix a lower quality fallback into the original's URL list.
        let fields = (containers + metadata).map { $0.obj("consumer") } + containers + metadata
        if !rows.contains(where: \.protectedMedia), let url = original(fields), !exports.contains(url) {
            let description = metadata.first { $0.num("width") > 0 && $0.num("height") > 0 } ?? [:]
            post.videos.append(resource(description, links: [url], cover: cover, source: .original))
            used.insert(url)
        }

        func add(_ row: Object, source: Source) {
            guard !Task.isCancelled, post.videos.count < WebLimits.alternatives, !row.protectedMedia else { return }
            if marked(row) { blocked = true; return }
            let urls = PlatformMedia.videoURLs(row)
            let links = urls.filter { !marked($0) && !exports.contains($0) && !used.contains($0) }
            guard !links.isEmpty else {
                if urls.contains(where: marked) { blocked = true }
                return
            }
            used.formUnion(links)
            var item = resource(row, links: links, cover: cover, source: source)
            if source == .playback && item.fps == nil { item.fps = movie.frames }
            post.videos.append(item)
        }
        for info in metadata {
            let opaque = object(info["opaque1"])
            guard !opaque.protectedMedia else { continue }
            for key in ["hd_screencast_stream", "hdScreencastStream", "default_screencast_stream", "defaultScreencastStream"] {
                guard let value = opaque[key] else { continue }
                if let url = value as? String, url.address != nil { add(["url": url], source: .cast) }
                else { add(object(value), source: .cast) }
            }
        }
        for row in rows { add(row, source: .playback) }
        if blocked && post.videos.isEmpty { post.warning = tr(unavailable) }
    }

    static let unavailable = "只找到带水印的视频，已跳过。"

    static func motion(_ video: Object, to item: inout Resource) {
        let streams = PlatformMedia.streams(video)
        let rows = streams.filter { !marked($0) }
        let exports = Set(streams.filter(marked).flatMap { PlatformMedia.videoURLs($0, includeFlagged: true) })
        PlatformMedia.attachMotion(rows, to: &item)
        item.motion.removeAll { marked($0) || exports.contains($0) }
        if !video.protectedMedia, !video.obj("media").protectedMedia, !video.obj("stream").protectedMedia,
           !video.obj("media").obj("stream").protectedMedia, !streams.contains(where: \.protectedMedia),
           let source = original([video.obj("consumer"), video]), !exports.contains(source) {
            item.motion = PlatformMedia.links([source] + item.motion, as: .video)
            if item.tag.isEmpty { item.tag = "实况" }
        }
        if item.motion.isEmpty { item.motionMillis = 0; item.tag = "" }
    }
}

extension Resource {
    var redVideoSource: RedVideo.Source? { kind == .video ? RedVideo.Source(rawValue: tag) : nil }
}

extension Post {
    var needsRedMediaRefresh: Bool {
        site == .red && (videos.contains { $0.redVideoSource == nil } ||
                         images.contains { $0.redOriginalCount == nil })
    }

    /// Preserve local files, captions and already classified options while an
    /// older snapshot is refreshed. Unknown URLs must not enter a new queue.
    mutating func removeUnclassifiedRedMedia() {
        guard site == .red else { return }
        videos.removeAll { $0.redVideoSource == nil }
        images.removeAll { $0.redOriginalCount == nil }
    }
}
