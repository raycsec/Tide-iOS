import Foundation
import AVFoundation

enum StreamPreview {
    /// DASH isn't a playlist understood by AVPlayer. For single-file MPDs use
    /// the original range-readable tracks. Otherwise cache only a short prefix.
    static func dash(_ media:Resource,folder:URL,session:URLSession)async throws->AVAsset {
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
        try fm.createDirectory(at:folder,withIntermediateDirectories:true)
        var budget=48*1024*1024
        for i in 0..<snippet.count {
            try Task.checkCancellation()
            let part=snippet[i]
            var req=Resolver.request(part.url,site:.web)
            req.httpShouldHandleCookies=false
            req.setValue("identity",forHTTPHeaderField:"Accept-Encoding")
            if let range=part.range{req.setValue("bytes=\(range.offset)-\(range.last)",forHTTPHeaderField:"Range")}
            let (stream,response)=try await session.bytes(for:req)
            defer{stream.task.cancel()}
            guard let http=response as? HTTPURLResponse,response.expectedContentLength<=Int64(budget) else{throw StreamIssue.tooLarge}
            if let r=part.range {
                guard let actual=SizeHeader.partial(http),actual.start==r.offset,actual.end==r.last else{throw StreamIssue.malformed}
            }else if http.statusCode != 200 {throw StreamIssue.malformed}
            var data=Data()
            for try await byte in stream {
                guard budget>0 else{throw StreamIssue.tooLarge}
                data.append(byte);budget-=1
            }
            try Task.checkCancellation()
            try data.write(to:StreamFiles.part(folder,i))
        }
        let path=folder.appendingPathComponent("clip")
        let ext=try await StreamFiles.assemble(snippet,folder:folder,to:path)
        return AVURLAsset(url:path.appendingPathExtension(ext))
    }
}
