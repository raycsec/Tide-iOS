import Foundation

// In-memory admission and retry only. Keep stored coverage, album references
// and the display identity of already completed rows exactly as they are.
private enum WebSubmission {
    // A signature or a token can be the only file selector, even for .mp4.
    // Normalize only when the request separately identifies its media.
    static let selectors: Set<String> = [
        "id","file_id","fileid","video_id","videoid","vid","media_id","image_id","pic_id",
        "photo_id","asset_id","item_id","resource_id","object_id","cid"
    ]
    static let temporary: Set<String> = [
        "sig","sign","signature","expires","expire","token","access_token","auth_key",
        "authkey","deadline","wssecret","wstime","x-signature","x-expires","xsec_token",
        "x-amz-signature","x-amz-date","x-amz-expires","x-amz-credential","x-amz-security-token",
        "x-goog-signature","x-goog-date","x-goog-expires","x-goog-credential"
    ]
    // Read the original escaped bytes, including empty fields. A lone field
    // cannot contain both a stable selector and a disposable parameter.
    static func address(_ raw:String) -> String {
        let bytes=raw.utf8
        guard let question=bytes.firstIndex(of:63),!bytes[..<question].contains(35) else{return raw}
        var start=bytes.index(after:question)
        let end=bytes[start...].firstIndex(of:35) ?? bytes.endIndex
        guard bytes[start..<end].contains(38) else{return raw}
        var identified=false,kept=false
        var copyFrom=bytes.startIndex,output=""
        while start<end {
            let stop=bytes[start..<end].firstIndex(of:38) ?? end
            let next=stop==end ? end:bytes.index(after:stop)
            var discard=false
            if let equal=bytes[start..<stop].firstIndex(of:61),bytes.distance(from:start,to:equal)<=20 {
                let name=raw[start..<equal].lowercased()
                if !identified,bytes.index(after:equal) != stop,selectors.contains(name) {identified=true}
                else {discard=temporary.contains(name)}
            }
            if discard {
                // Leading removals consume the following ampersand. Otherwise
                // remove the preceding one, retaining repeated empty fields.
                let cut=kept ? bytes.index(before:start):start
                output.append(contentsOf:raw[copyFrom..<cut])
                copyFrom=kept ? stop:next
            } else {kept=true}
            start=next
        }
        guard identified,copyFrom != bytes.startIndex else{return raw}
        output.append(contentsOf:raw[copyFrom...])
        return output
    }
}

extension Transfer {
    var submissionIdentity:String {
        let item=asset
        guard site == .web,item.key.isEmpty,let url=item.urls.first,
              let source,!source.isFileURL else{return contentIdentity}
        let raw=url.absoluteString,address=WebSubmission.address(raw)
        var key="web|"+HistoryFavorites.key(HistoryItem(self))+"|"+item.kind.rawValue
        key.reserveCapacity(key.utf8.count+address.utf8.count+96)
        func part(_ value:String?) {
            let text=value ?? ""
            key+="|\(text.utf8.count):"
            key+=text
        }
        // Both references are outside the length-framed string alphabet.
        // Compare canonical values so independently refreshed URLs still match.
        func link(_ value:String?,matching other:String?=nil) {
            if let value,!value.isEmpty {
                if value==address {key+="|@";return}
                if value==other {key+="|=";return}
            }
            part(value)
        }
        func normalized(_ value:String) -> String {
            value==raw ? address:WebSubmission.address(value)
        }
        part(address)
        part(item.codec)
        part("\(item.w)x\(item.h)")
        if item.kind == .video {
            part(item.tag)
            part(item.fps.map {String($0)})
            part(String(item.rate))
            let master=item.stream?.master?.absoluteString
            let manifest=master.map(normalized)
            let group=item.videoGroup.map { value -> String in
                if value==raw {return address}
                if value.hasPrefix("https://") || value.hasPrefix("http://") {
                    if value==master,let manifest {return manifest}
                    if let url=URL(string:value) {return normalized(url.absoluteString)}
                }
                return value
            }
            link(group)
            let audio=item.audio.first?.absoluteString
            let track=audio.map(normalized)
            link(track)
            if let stream=item.stream {
                part(stream.kind.rawValue)
                link(manifest,matching:group)
                part(stream.videoID)
                part(stream.audioID)
                let alternate=stream.audio?.absoluteString
                link(alternate==audio ? track:alternate.map(normalized),matching:track)
            }
        } else {
            link(item.photoSource.map {normalized($0.absoluteString)})
            link(item.motion.first.map {normalized($0.absoluteString)})
        }
        return key
    }
}

/// Snapshot the user's selection before awaiting PhotoKit or a confirmation.
/// One decision covers the full batch, including all parts of a Live Photo.
struct DownloadBatch {
    let items:[Resource]
    let duplicates:Set<UUID>
    var duplicateCount:Int {items.lazy.filter{duplicates.contains($0.id)}.count}
    var newCount:Int {items.count-duplicateCount}

    // Re-evaluate at commit too. A shortcut may add a task while an album
    // confirmation is open. A paused item must never start a second copy.
    static func available(_ items:[Resource],post:Post,queue:[Transfer])->[Resource] {
        var seen=Set(queue.lazy.filter{$0.active || $0.phase == .paused}.map(\.submissionIdentity))
        return items.filter { item in
            let probe=Transfer(title:post.title,site:post.site,asset:item,album:false,retries:0,source:post.source)
            return seen.insert(probe.submissionIdentity).inserted
        }
    }

    static func checked(_ items:[Resource],post:Post)async->Self {
        let ids=await AlbumDuplicates.matchingIDs(in:items,post:post)
        return Self(items:items,duplicates:ids)
    }
    func selected(keepDuplicates:Bool)->[Resource] {
        keepDuplicates ? items : items.filter{!duplicates.contains($0.id)}
    }
}
