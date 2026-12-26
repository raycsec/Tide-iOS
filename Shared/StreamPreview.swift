import Foundation
import AVFoundation

enum StreamPreview {
    /// DASH isn't a playlist understood by AVPlayer. For single-file MPDs use
    /// the original range-readable tracks. Otherwise cache only a short prefix.
    static func dash(_ media:Resource,area:PreviewScratch,session:URLSession)async throws->AVAsset {
        let folder=area.folder
        let plan=try await StreamLoader.plan(media)
        if plan.video.count==1 && plan.sound.count<=1 && plan.video[0].range==nil && plan.sound.first?.range==nil {
            let video=AVURLAsset(url:plan.video[0].url)
            guard let audio=plan.sound.first else{return video}
            let composition=AVMutableComposition()
            let sources:[(AVURLAsset,AVMediaType)]=[(video,.video),(AVURLAsset(url:audio.url),.audio)]
            for (asset,kind) in sources {
                guard let track=try await asset.loadTracks(withMediaType:kind).first,
                      let target=composition.addMutableTrack(withMediaType:kind,preferredTrackID:kCMPersistentTrackID_Invalid)
                else{throw StreamIssue.conversion}
                try target.insertTimeRange(try await track.load(.timeRange),of:track,at:.zero)
                if kind == .video {target.preferredTransform=try await track.load(.preferredTransform)}
            }
            return composition
        }
        let snippet=StreamPlan(video:Array(plan.video.prefix(4)),sound:Array(plan.sound.prefix(6)))
        let fm=FileManager.default
        var budget=PreviewLimits.dash
        for i in 0..<snippet.count {
            try Task.checkCancellation()
            let part=snippet[i]
            var req=Resolver.request(part.url,site:.web)
            req.httpShouldHandleCookies=false
            req.setValue("identity",forHTTPHeaderField:"Accept-Encoding")
            let file=StreamFiles.part(folder,i)
            guard budget > 0 else {throw StreamIssue.tooLarge}
            if let r=part.range {
                guard r.count > 0, r.count <= Int64(budget) else {throw StreamIssue.tooLarge}
                req.setValue("bytes=\(r.offset)-\(r.last)",forHTTPHeaderField:"Range")
                budget -= try await PreviewLimits.fetch(req,session:session,to:file,limit:budget,quota:area.quota) { http in
                    guard let actual=SizeHeader.partial(http),actual.start==r.offset,actual.end==r.last
                    else {throw StreamIssue.malformed}
                    return Int(r.count)
                }
            } else {
                budget -= try await PreviewLimits.fetch(req,session:session,to:file,limit:budget,quota:area.quota)
            }
        }
        try Task.checkCancellation()
        let path=folder.appendingPathComponent("clip")
        // The join, optional remux and final mux can coexist briefly.
        try area.quota.charge(3 * (PreviewLimits.dash - budget) + 2 * PreviewLimits.mib, at:path, forceCheck:true)
        let ext=try await StreamFiles.assemble(snippet,folder:folder,to:path)
        for i in 0..<snippet.count { try? fm.removeItem(at:StreamFiles.part(folder,i)) }
        return AVURLAsset(url:path.appendingPathExtension(ext))
    }
}
