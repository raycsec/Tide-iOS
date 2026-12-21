#if DEBUG && targetEnvironment(simulator)
import Foundation
import AVFoundation

// The simulator supplies two local tracks through HTTP semantics. No user cookies or
// assets enter the test, and requests without the normal source headers fail.
private final class FixtureSource:URLProtocol {
    static var video=Data()
    static var audio=Data()
    override class func canInit(with request:URLRequest)->Bool {request.url?.host=="tide.invalid"}
    override class func canonicalRequest(for request:URLRequest)->URLRequest {request}
    override func stopLoading(){}
    override func startLoading(){
        guard let url=request.url,request.value(forHTTPHeaderField:"Referer")==Site.bili.ref else{
            client?.urlProtocol(self,didFailWithError:URLError(.noPermissionsToReadFile));return
        }
        let audio=url.lastPathComponent=="a.m4s"
        let data=audio ? Self.audio:Self.video
        var headers=["Content-Type":audio ? "audio/mp4":"video/mp4","Accept-Ranges":"bytes"]
        var result=data,status=200
        if let tag=request.value(forHTTPHeaderField:"Range") {
            let range=tag.dropFirst(6).split(separator:"-").compactMap{Int($0)}
            guard range.count==2,range[0]>=0,range[0]<data.count,range[1]>=range[0] else{
                client?.urlProtocol(self,didFailWithError:URLError(.badServerResponse));return
            }
            let hi=min(range[1],data.count-1)
            result=data.subdata(in:range[0]..<(hi+1))
            headers["Content-Range"]="bytes \(range[0])-\(hi)/\(data.count)"
            status=206
        }
        headers["Content-Length"]=String(result.count)
        let response=HTTPURLResponse(url:url,statusCode:status,httpVersion:"HTTP/1.1",headerFields:headers)!
        client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:result)
        client?.urlProtocolDidFinishLoading(self)
    }
}
@MainActor enum StreamProbe {
    static func silence(_ url:URL)throws {
        let file=try AVAudioFile(forWriting:url,settings:[
            AVFormatIDKey:kAudioFormatMPEG4AAC,AVSampleRateKey:44100,AVNumberOfChannelsKey:1,AVEncoderBitRateKey:64000
        ])
        guard let block=AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:88200) else{throw Problem("PCM fixture failed")}
        block.frameLength=block.frameCapacity
        block.floatChannelData?[0].update(repeating:0,count:88200)
        try file.write(from:block)
    }
    static func pairedAudio(photo:URL,movie:URL) async throws -> String {
        let fm=FileManager.default
        let folder=URL.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:folder,withIntermediateDirectories:false)
        defer {try? fm.removeItem(at:folder)}
        let sound=folder.appendingPathComponent("silent.m4a")
        let original=folder.appendingPathComponent("source.mov")
        let jpeg=folder.appendingPathComponent("paired.jpg")
        let paired=folder.appendingPathComponent("paired.mov")
        let bad=folder.appendingPathComponent("missing.mov")
        try silence(sound)
        try await Library.merge(movie,audio:sound,out:original)
        let inputJPEG=try Data(contentsOf:photo),inputVideo=try Data(contentsOf:original)
        try await Library.pair(photo,motion:original,output:jpeg,video:paired)
        let savedImage=try Data(contentsOf:jpeg),savedMovie=try Data(contentsOf:paired)
        let source=AVURLAsset(url:original),result=AVURLAsset(url:paired)
        let marker=Data([255,218])
        guard let a=inputJPEG.range(of:marker),let b=savedImage.range(of:marker),
              inputJPEG[a.lowerBound...].elementsEqual(savedImage[b.lowerBound...]),
              let id=LiveJPEG.identifier(savedImage),
              let pairedID=try await result.loadMetadata(for:.quickTimeMetadata).first(where:{$0.identifier == .quickTimeMetadataContentIdentifier}),
              try await pairedID.load(.stringValue)==id,
              !(try await result.loadTracks(withMediaType:.metadata)).isEmpty else {
            throw Problem("Timed pair verification failed")
        }
        for kind in [AVMediaType.video,.audio] {
            guard let before=try await source.loadTracks(withMediaType:kind).first,
                  let after=try await result.loadTracks(withMediaType:kind).first,
                  let first=try await before.load(.formatDescriptions).first,
                  let last=try await after.load(.formatDescriptions).first,
                  CMFormatDescriptionGetMediaSubType(first)==CMFormatDescriptionGetMediaSubType(last),
                  try await after.load(.timeRange).duration.seconds>1 else {
                throw Problem("Audio or video track was lost")
            }
        }
        // Cancellation and invalid media must not spoil a completed pair.
        let aborted=Task {
            try? await Task.sleep(for:.seconds(1))
            try await Library.pair(photo,motion:original,output:jpeg,video:paired)
        }
        aborted.cancel()
        do {try await aborted.value;throw Problem("Cancelled pair completed")} catch is CancellationError {}
        try Data("Incomplete media".utf8).write(to:bad)
        var rejected=false
        do {try await Library.pair(photo,motion:bad,output:jpeg,video:paired)}
        catch {rejected=true}
        let names=try fm.contentsOfDirectory(atPath:folder.path)
        guard rejected,!names.contains(where:{$0.contains(".building.")}),
              try Data(contentsOf:jpeg)==savedImage,try Data(contentsOf:paired)==savedMovie,
              try Data(contentsOf:photo)==inputJPEG,try Data(contentsOf:original)==inputVideo else {
            throw Problem("Interrupted pair damaged source or output")
        }
        return "PASS: async Live Photo video, AAC and metadata tracks, JPEG scan, cancellation and damaged input recovery"
    }
    static func run(movie:URL) async throws ->String {
        let audio=URL.temporaryDirectory.appendingPathComponent("silent.m4a")
        try silence(audio)
        FixtureSource.video=try Data(contentsOf:movie)
        FixtureSource.audio=try Data(contentsOf:audio)
        let cfg=URLSessionConfiguration.ephemeral
        cfg.protocolClasses=[FixtureSource.self]
        let session=URLSession(configuration:cfg)
        let preview=PreviewPlayer(connection:session)
        let v=URL(string:"https://tide.invalid/v.m4s")!
        let a=URL(string:"https://tide.invalid/a.m4s")!
        defer {preview.stop();session.invalidateAndCancel();try? FileManager.default.removeItem(at:audio)}
        preview.player.isMuted=true
        preview.play(Resource(kind:.video,urls:[v],audio:[a]),site:.bili)
        for _ in 0..<120 {
            try await Task.sleep(for:.milliseconds(200))
            if !preview.issue.isEmpty {break}
            if preview.player.currentTime().seconds>0.10,let asset=preview.player.currentItem?.asset {
                let sound=try await asset.loadTracks(withMediaType:.audio)
                let picture=try await asset.loadTracks(withMediaType:.video)
                guard !sound.isEmpty,!picture.isEmpty else{break}
                let mode=preview.bufferingLocally ? "cache":"range"
                return "PASS: AVPlayer \(mode) playback with Bilibili Referer, video and silent AAC tracks"
            }
        }
        return "Preview test did not advance: "+preview.issue
    }
}
#endif
