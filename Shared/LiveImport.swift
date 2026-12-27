import Foundation

// Build media from a post resolved on this device. Only native App Intents
// enqueue this selection. External URLs can open a preview but cannot queue jobs.
enum ShortcutMedia {
    static func select(_ post:Post,kind:String,videoLimit:Int,photoChoice:RedPhoto.Choice = .skip)->[Resource] {
        var picked=[Resource]()
        for candidate in post.images {
            guard var image = RedPhoto.approved(candidate, choice: photoChoice) else { continue }
            if !image.motion.isEmpty {image.kind = .live}
            if kind=="all" || (kind=="images" && image.kind == .image) ||
                (kind=="live" && image.kind == .live) {picked.append(image)}
        }
        if kind=="video" || kind=="all" {
            for clip in post.clipGroups {
                guard var video=clip.preferred(limit:videoLimit) else{continue}
                if let sound=video.sounds.first {video.audio=sound.urls}
                picked.append(video)
            }
        }
        return picked
    }
    static func text(_ post:Post,field:String)throws->String {
        switch field {
        case "title":return post.title
        case "body":return post.text
        case "source":return post.source.absoluteString
        case "json":
            let encoder=JSONEncoder()
            encoder.outputFormatting=[.withoutEscapingSlashes,.sortedKeys]
            return String(decoding:try encoder.encode(post),as:UTF8.self)
        case "links":
            return select(post,kind:"all",videoLimit:0).flatMap{ item in
                [item.urls.first,item.motion.first,item.audio.first].compactMap{$0?.absoluteString}
            }.joined(separator:"\n")
        default:return post.caption
        }
    }
}
