import Foundation

/// Preview URLs never become retries for a full-size image.
enum RedPhoto {
    enum Choice: Sendable { case skip, preview, watermarked }

    /// Never place both kinds of restricted images in one retry list.
    struct Limited: Codable, Hashable, Sendable {
        let preview: URL?
        let watermarked: URL?
        var label: String {
            if preview == nil { return tr("仅有带水印图") }
            return watermarked == nil ? tr("仅有预览图") : tr("预览图或带水印图")
        }
    }

    struct Prompt {
        let total: Int
        let previews: Int
        let watermarked: Int
        init?<Items: Sequence>(_ items: Items, kind: String = "all") where Items.Element == Resource {
            guard kind == "all" || kind == "images" else { return nil }
            var count = 0, previews = 0, marks = 0
            for item in items {
                guard let limited = item.redLimited else { continue }
                count += 1
                if limited.preview != nil { previews += 1 }
                if limited.watermarked != nil { marks += 1 }
            }
            guard count > 0 else { return nil }
            total = count
            self.previews = previews
            watermarked = marks
        }
    }

    static func approved(_ item: Resource, choice: Choice) -> Resource? {
        guard let limited = item.redLimited else { return item }
        let url: URL?
        switch choice {
        case .skip: return nil
        case .preview: url = limited.preview
        case .watermarked: url = limited.watermarked
        }
        guard let url, WebLink.accepts(url, as: .image), WebLink.stream(url) == nil else { return nil }
        var result = Resource(kind: .image, urls: [url], preview: url)
        result.id = item.id
        // History tracks a single gallery position even if the approved
        // representation differs from the one displayed in the grid.
        result.photoSource = item.urls.first
        result.redOriginalCount = 0
        result.tag = choice == .preview ? "预览图" : "带水印图"
        return result
    }

    private static func preview(_ url: URL) -> Bool {
        let path = url.path.lowercased()
        if path.contains("/thumbnail/") || path.contains("/thumb/") || path.contains("/preview/") { return true }
        guard let start = path.firstIndex(of: "!") else { return false }
        let style = path[path.index(after: start)...]
        return style.contains("_prv") || style.hasPrefix("prv") || style.contains("thumb") || style.contains("preview")
    }

    private static func keyFromWebImage(_ url: URL) -> String? {
        guard let host = url.host?.lowercased(), host.hasPrefix("sns-webpic-"),
              host.hasSuffix(".xhscdn.com") else { return nil }
        let path = url.path.split(separator: "/", maxSplits: 2)
        guard path.count == 3, path[0].allSatisfy(\.isNumber) else { return nil }
        return String(path[2].prefix { $0 != "!" })
    }

    private static func original(_ key: String) -> URL? {
        guard !key.isEmpty, key.utf8.count <= 1024, !key.hasPrefix("/"), !key.contains(".."),
              !key.one(#"^([a-zA-Z0-9_./~-]+)$"#).isEmpty,
              let url = ("https://sns-img-bd.xhscdn.com/" + key).address,
              WebLink.accepts(url, as: .image), WebLink.stream(url) == nil else { return nil }
        return url
    }

    static func collect(_ row: Object) -> Resource? {
        let marked = MediaWatermark.flagged(row)
        var previews = ["urlPre", "url_pre", "thumbnail", "thumbUrl", "thumb_url",
                        "previewUrl", "preview_url"].compactMap { row.str($0).address }
        var watermarked = ["watermarkUrl", "watermark_url", "waterMarkUrl"]
            .compactMap { row.str($0).address }
        var originals = ["urlOriginal", "url_original", "originalUrl", "original_url"]
            .compactMap { row.str($0).address }
        var details = [URL]()
        let entries = row.firstRows("infoList", "info_list").prefix(WebLimits.alternatives).sorted {
            $0.num("width") * $0.num("height") > $1.num("width") * $1.num("height")
        }
        for info in entries {
            guard let url = info.str("url").address else { continue }
            let scene = info.firstText("imageScene", "image_scene", "scene").uppercased()
            if MediaWatermark.flagged(info) || scene.contains("WATERMARK") || scene.hasSuffix("_WM") {
                watermarked.append(url)
            } else if scene.contains("PREVIEW") || scene.contains("THUMB") || scene == "PRV" || scene.hasSuffix("_PRV") {
                previews.append(url)
            } else if scene == "ORIGINAL" || scene.hasSuffix("_ORIGINAL") || scene.hasSuffix("_ORIGIN") {
                originals.append(url)
            } else { details.append(url) }
        }
        details += ["url", "urlDefault", "url_default", "src"].compactMap { row.str($0).address }
        details += row.urls("url_list") + row.urls("urlList")
        let candidates = originals + details
        previews += candidates.filter(preview)
        watermarked += (candidates + previews).filter { marked || MediaWatermark.flagged($0) }
        let markedSet = Set(watermarked)
        let excluded = markedSet.union(previews)
        func usable(_ url: URL) -> Bool { !excluded.contains(url) }
        originals = originals.filter(usable)
        details = details.filter(usable)
        var key = row.firstText("fileId", "file_id")
        if key.isEmpty {
            key = (originals + details).lazy.compactMap(keyFromWebImage).first ?? ""
        }
        let source = marked ? nil : original(key)
        if let source, !excluded.contains(source) { originals.insert(source, at: 0) }
        originals = PlatformMedia.links(originals, as: .image)
        let links = PlatformMedia.links(originals + details, as: .image)
        guard let first = links.first else {
            func valid(_ url: URL) -> Bool { WebLink.accepts(url, as: .image) && WebLink.stream(url) == nil }
            let limited = Limited(preview: previews.first { valid($0) && !markedSet.contains($0) },
                                  watermarked: watermarked.first(where: valid))
            guard let display = limited.preview ?? limited.watermarked else { return nil }
            // This URL is only for rendering. A transfer needs an explicit
            // decision, which creates a fresh, single-source resource.
            var item = Resource(kind: .image, urls: [display], preview: display)
            item.redOriginalCount = 0
            item.redLimited = limited
            return item
        }
        var item = Resource(kind: .image, urls: links, preview: first, w: row.num("width"), h: row.num("height"))
        item.redOriginalCount = originals.count
        if let source, first == source { item.key = key }
        return item
    }

    /// Add the same file ID on a second host only at transfer time. This keeps
    /// duplicate probes and duplicate choices out of the format picker.
    static func transferURLs(_ item: Resource) -> [URL] {
        guard item.redLimited == nil else { return [] }
        guard item.kind != .video, let count = item.redOriginalCount, count > 0, !item.key.isEmpty,
              let index = item.urls.prefix(count).firstIndex(where: {
                  $0.host == "sns-img-bd.xhscdn.com" && $0.path == "/" + item.key && $0.query == nil
              }), var parts = URLComponents(url: item.urls[index], resolvingAgainstBaseURL: false) else { return item.urls }
        parts.host = "sns-img-qc.xhscdn.com"
        guard let mirror = parts.url, WebLink.accepts(mirror, as: .image),
              !item.urls.contains(mirror) else { return item.urls }
        var urls = item.urls
        urls.insert(mirror, at: index + 1)
        return urls
    }

    /// A fast response or a larger derivative cannot displace an original.
    static func ranked(_ item: Resource, measured: [URL]) -> [URL] {
        let sizes = Set(measured)
        let order = measured + item.urls.filter { !sizes.contains($0) }
        guard let count = item.redOriginalCount, count > 0 else { return order }
        let originals = Set(item.urls.prefix(count))
        return order.filter { originals.contains($0) } + order.filter { !originals.contains($0) }
    }
}
