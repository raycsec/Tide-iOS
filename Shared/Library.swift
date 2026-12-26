import Foundation
@preconcurrency import AVFoundation
import CoreMedia
import Photos
import ImageIO
import UniformTypeIdentifiers

enum Library {
    static func prepare() async -> Bool {
        var s=PHPhotoLibrary.authorizationStatus(for:.addOnly)
        if s == .notDetermined {s=await PHPhotoLibrary.requestAuthorization(for:.addOnly)}
        return s == .authorized || s == .limited
    }
    static func add(_ item:Transfer) async throws {
        guard await prepare() else {throw Problem("请允许添加到相册，文件仍保留在下载中。")}
        let main=item.resultURL
        let files=item.asset.kind == .live ? [main,item.file("paired.mov")]:[main]
        try await MediaAssembly.perform(files,at:main) { _ in
            try Task.checkCancellation()
            let marker=PhotoIndex.Pending()
            try await PHPhotoLibrary.shared().performChanges {
                let create=PHAssetCreationRequest.forAsset()
                create.addResource(with:item.asset.kind == .video ? .video:.photo,fileURL:main,options:nil)
                if item.asset.kind == .live {
                    create.addResource(with:.pairedVideo,fileURL:item.file("paired.mov"),options:nil)
                }
                marker.id=create.placeholderForCreatedAsset?.localIdentifier
            }
            if let id=marker.id {PhotoIndex.append(id,transfer:item)}
        }
    }

    private struct TrackLength {
        let kind: AVMediaType
        let seconds: Double
        let fps: Double
        init(_ track: AVAssetTrack, seconds: Double) async {
            kind=track.mediaType
            self.seconds=seconds
            fps=track.mediaType == .video ? Double((try? await track.load(.nominalFrameRate)) ?? 0):0
        }
    }

    /// A complete video track can conceal truncated audio in the overall
    /// movie duration. Compare each kind independently of track order.
    private static func validateTracks(_ asset:AVURLAsset,against expected:[TrackLength])async throws {
        for kind in [AVMediaType.video,.audio] {
            let source=expected.filter{$0.kind==kind}.sorted{$0.seconds>$1.seconds}
            guard !source.isEmpty else{continue}
            let tracks=try await asset.loadTracks(withMediaType:kind)
            guard tracks.count>=source.count else{throw DownloadBudget.Failure.invalid}
            var durations=[Double]()
            for track in tracks {
                try Task.checkCancellation()
                let duration=try await track.load(.timeRange).duration.seconds
                guard duration.isFinite,duration>=0 else{throw DownloadBudget.Failure.invalid}
                durations.append(duration)
            }
            for (before,after) in zip(source,durations.sorted(by:>)) {
                guard MediaAssembly.completeDuration(after,expected:before.seconds,fps:before.fps) else{
                    throw DownloadBudget.Failure.invalid
                }
            }
        }
    }

    static func merge(_ input:URL,audio:URL,out:URL) async throws {
        try Task.checkCancellation()
        let working=out.appendingPathExtension("building.mov")
        try await MediaAssembly.perform([input,audio],at:out,prepare:{
            let fm=FileManager.default
            if fm.fileExists(atPath:working.path) {try fm.removeItem(at:working)}
        }) { allowance in
            defer {try? FileManager.default.removeItem(at:working)}
            let limit=MediaAssembly.OutputLimit(file:working,maximum:allowance)
            try await limit.observe {
                try await mergeTracks(input,audio:audio,working:working,allowance:allowance)
            }
            try Task.checkCancellation()
            try StreamOutput.install(working,at:out)
        }
    }
    private static func mergeTracks(_ input:URL,audio:URL,working:URL,allowance:Int64)async throws {
        let c=AVMutableComposition()
        var expected=[TrackLength]()
        for (url,kind) in [(input,AVMediaType.video),(audio,AVMediaType.audio)] {
            let src=AVURLAsset(url:url)
            guard let track=try await src.loadTracks(withMediaType:kind).first,
                  let dest=c.addMutableTrack(withMediaType:kind,preferredTrackID:kCMPersistentTrackID_Invalid) else {
                throw Problem("当前设备不能合并此编码，两个原始文件均已保留。")
            }
            let range=try await track.load(.timeRange)
            guard range.duration.seconds.isFinite,range.duration.seconds>0 else{throw DownloadBudget.Failure.invalid}
            expected.append(await TrackLength(track,seconds:range.duration.seconds))
            try dest.insertTimeRange(range,of:track,at:.zero)
            if kind == .video {dest.preferredTransform=try await track.load(.preferredTransform)}
        }
        try Task.checkCancellation()
        guard let exporter=AVAssetExportSession(asset:c,presetName:AVAssetExportPresetPassthrough) else{throw Problem("原始轨道无法合并，可在下载中导出。")}
        exporter.fileLengthLimit=allowance
        try await exporter.export(to:working,as:.mov)
        try MediaAssembly.validate([working],maximum:allowance)
        let written=AVURLAsset(url:working)
        let duration=try await written.load(.duration).seconds
        let sourceDuration=try await c.load(.duration).seconds
        guard MediaAssembly.completeDuration(duration,expected:sourceDuration) else{throw DownloadBudget.Failure.invalid}
        try await validateTracks(written,against:expected)
    }
    static func pair(_ photo:URL,motion:URL,output:URL,video:URL) async throws {
        try Task.checkCancellation()
        let pair=MediaAssembly.Pair(still:output,movie:video)
        try await MediaAssembly.perform([photo,motion],at:video,prepare:{try pair.prepare()}) { allowance in
            defer {pair.discard()}
            let id=try LiveJPEG.prepare(photo,output:pair.stagedStill)
            try Task.checkCancellation()
            let stillSize=try StreamOutput.length(pair.stagedStill)
            guard stillSize<allowance else{throw DownloadBudget.Failure.tooLarge}
            try await pairMotion(motion,with:id,to:pair.stagedMovie,allowance:allowance-stillSize)
            try Task.checkCancellation()
            try MediaAssembly.validate([pair.stagedStill,pair.stagedMovie],maximum:allowance)
            try pair.publish()
        }
    }

    private static func pairMotion(_ motion:URL,with id:String,to video:URL,allowance:Int64) async throws {
        let asset=AVURLAsset(url:motion)
        let duration=try await asset.load(.duration)
        let tracks=try await asset.load(.tracks)
        guard tracks.contains(where:{$0.mediaType == .video}),duration.seconds.isFinite,duration.seconds>0 else{throw Problem("实况缺少动态视频。")}
        guard tracks.count<=32,duration.seconds<=3600 else{throw DownloadBudget.Failure.tooLarge}
        let budget=MediaAssembly.PacketBudget(bytes:allowance,output:video)
        let reader=try AVAssetReader(asset:asset)
        let writer=try AVAssetWriter(outputURL:video,fileType:.mov)
        let marker=AVMutableMetadataItem()
        marker.identifier = .quickTimeMetadataContentIdentifier
        marker.value=id as NSString
        marker.dataType=kCMMetadataBaseDataType_UTF8 as String
        writer.metadata=[marker]
        typealias Samples = AVAssetReaderOutput.Provider<CMReadySampleBuffer<CMSampleBuffer.DynamicContent>>
        var pipes:[(Samples,AVAssetWriterInput.SampleBufferReceiver,Bool)]=[]
        var expected=[TrackLength]()
        for t in tracks where t.mediaType == .video || t.mediaType == .audio {
            try Task.checkCancellation()
            let length=try await t.load(.timeRange).duration.seconds
            if length.isFinite && length>0 {expected.append(await TrackLength(t,seconds:length))}
            guard let hint=try await t.load(.formatDescriptions).first else {throw Problem("动态视频格式不兼容，原件已保留。")}
            let from=AVAssetReaderTrackOutput(track:t,outputSettings:nil)
            let to=AVAssetWriterInput(mediaType:t.mediaType,outputSettings:nil,sourceFormatHint:hint)
            if t.mediaType == .video {to.transform=try await t.load(.preferredTransform)}
            guard reader.canAdd(from),writer.canAdd(to) else{throw Problem("动态视频格式不兼容，原件已保留。")}
            pipes.append((reader.outputProvider(for:from),writer.inputReceiver(for:to),t.mediaType == .video))
        }
        guard !pipes.isEmpty else{throw Problem("实况视频没有可读取的轨道。")}
        let name="com.apple.quicktime.still-image-time"
        let fields:[String:Any]=[kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String:"mdta/"+name,
                                 kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String:kCMMetadataBaseDataType_SInt8 as String]
        var format:CMFormatDescription?
        let status=CMMetadataFormatDescriptionCreateWithMetadataSpecifications(allocator:kCFAllocatorDefault,metadataType:kCMMetadataFormatType_Boxed,metadataSpecifications:[fields] as CFArray,formatDescriptionOut:&format)
        guard status==noErr,let format=format else{throw Problem("无法建立实况时间标记。")}
        let meta=AVAssetWriterInput(mediaType:.metadata,outputSettings:nil,sourceFormatHint:format)
        guard writer.canAdd(meta) else{throw Problem("不能写入实况时间标记。")}
        let metadata=writer.inputMetadataReceiver(for:meta)
        try Task.checkCancellation()
        try reader.start()
        defer {
            if reader.status == .reading {reader.cancelReading()}
            if writer.status == .writing {writer.cancelWriting()}
        }
        try writer.start()
        writer.startSession(atSourceTime:.zero)
        let still=AVMutableMetadataItem()
        still.keySpace = .quickTimeMetadata
        still.key=name as NSString
        still.value=NSNumber(value:Int8(0))
        still.dataType=kCMMetadataBaseDataType_SInt8 as String
        let time=CMTime(seconds:duration.seconds/2,preferredTimescale:600)
        let range=CMTimeRange(start:time,duration:CMTime(value:1,timescale:30))
        let stillGroup=AVTimedMetadataGroup(items:[still],timeRange:range)
        // A separate producer per track observes AVFoundation backpressure.
        // Waiting for one input must not prevent the others from advancing.
        try await withThrowingTaskGroup(of:Void.self) { group in
            group.addTask { try await budget.outputLimit.watch() }
            group.addTask {
                try Task.checkCancellation()
                try await metadata.append(stillGroup)
                metadata.finish()
            }
            for (provider,receiver,isVideo) in pipes {
                group.addTask {
                    var wrote=false
                    while let packet=try await provider.next() {
                        try Task.checkCancellation()
                        try budget.consume(packet.totalSampleSize)
                        try await receiver.append(packet)
                        wrote=true
                    }
                    if isVideo && !wrote {throw Problem("实况缺少动态视频。")}
                    receiver.finish()
                }
            }
            do {
                // The guard only exits by throwing. Count metadata plus all
                // track producers, and then stop its sleeping task.
                for _ in 0...pipes.count { _=try await group.next() }
                group.cancelAll()
            } catch {
                // Unblock sibling producers before the group waits for them.
                group.cancelAll()
                if reader.status == .reading {reader.cancelReading()}
                if writer.status == .writing {writer.cancelWriting()}
                throw error
            }
        }
        try Task.checkCancellation()
        guard reader.status == .completed,writer.status == .writing else{
            throw Problem("合成实况失败，原件已保留。")
        }
        await writer.finishWriting()
        guard writer.status == .completed else{throw Problem("实况视频写入失败。")}
        try Task.checkCancellation()
        let written=AVURLAsset(url:video)
        guard let savedMarker=try await written.loadMetadata(for:.quickTimeMetadata).first(where:{$0.identifier == .quickTimeMetadataContentIdentifier}),
              try await savedMarker.load(.stringValue)==id,
              !(try await written.loadTracks(withMediaType:.metadata)).isEmpty else{throw DownloadBudget.Failure.invalid}
        try await validateTracks(written,against:expected)
    }
}
