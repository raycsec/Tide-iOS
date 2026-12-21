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
    static func merge(_ input:URL,audio:URL,out:URL) async throws {
        let c=AVMutableComposition()
        for (url,kind) in [(input,AVMediaType.video),(audio,AVMediaType.audio)] {
            let src=AVURLAsset(url:url)
            guard let track=try await src.loadTracks(withMediaType:kind).first,
                  let dest=c.addMutableTrack(withMediaType:kind,preferredTrackID:kCMPersistentTrackID_Invalid) else {
                throw Problem("当前设备不能合并此编码，两个原始文件均已保留。")
            }
            let range=try await track.load(.timeRange)
            try dest.insertTimeRange(range,of:track,at:.zero)
            if kind == .video {dest.preferredTransform=try await track.load(.preferredTransform)}
        }
        try? FileManager.default.removeItem(at:out)
        guard let exporter=AVAssetExportSession(asset:c,presetName:AVAssetExportPresetPassthrough) else{throw Problem("原始轨道无法合并，可在下载中导出。")}
        try await exporter.export(to:out,as:.mov)
    }
    static func pair(_ photo:URL,motion:URL,output:URL,video:URL) async throws {
        try Task.checkCancellation()
        let fm=FileManager.default
        // Keep both originals and any existing pair intact while writing.
        // A killed preview must not leave a half-written MOV in PairCache.
        let stillWork=output.appendingPathExtension("building.jpg")
        let movieWork=video.appendingPathExtension("building.mov")
        for file in [stillWork,movieWork] where fm.fileExists(atPath:file.path) {try fm.removeItem(at:file)}
        defer {
            try? fm.removeItem(at:stillWork)
            try? fm.removeItem(at:movieWork)
        }
        let id=try LiveJPEG.prepare(photo,output:stillWork)
        try Task.checkCancellation()
        try await pairMotion(motion,with:id,to:movieWork)
        try Task.checkCancellation()
        // Each private transfer folder has one writer. Publish the movie
        // last so that a valid cache hit always means both parts are ready.
        for file in [video,output] where fm.fileExists(atPath:file.path) {try fm.removeItem(at:file)}
        try fm.moveItem(at:stillWork,to:output)
        do {try fm.moveItem(at:movieWork,to:video)}
        catch {try? fm.removeItem(at:output);throw error}
    }

    private static func pairMotion(_ motion:URL,with id:String,to video:URL) async throws {
        let asset=AVURLAsset(url:motion)
        let duration=try await asset.load(.duration)
        let tracks=try await asset.load(.tracks)
        guard tracks.contains(where:{$0.mediaType == .video}),duration.seconds.isFinite,duration.seconds>0 else{throw Problem("实况缺少动态视频。")}
        let reader=try AVAssetReader(asset:asset)
        let writer=try AVAssetWriter(outputURL:video,fileType:.mov)
        let marker=AVMutableMetadataItem()
        marker.identifier = .quickTimeMetadataContentIdentifier
        marker.value=id as NSString
        marker.dataType=kCMMetadataBaseDataType_UTF8 as String
        writer.metadata=[marker]
        typealias Samples = AVAssetReaderOutput.Provider<CMReadySampleBuffer<CMSampleBuffer.DynamicContent>>
        var pipes:[(Samples,AVAssetWriterInput.SampleBufferReceiver,Bool)]=[]
        for t in tracks where t.mediaType == .video || t.mediaType == .audio {
            try Task.checkCancellation()
            guard let hint=try await t.load(.formatDescriptions).first else {throw Problem("动态视频格式不兼容，原件已保留。")}
            let from=AVAssetReaderTrackOutput(track:t,outputSettings:nil)
            from.alwaysCopiesSampleData=false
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
                        try await receiver.append(packet)
                        wrote=true
                    }
                    if isVideo && !wrote {throw Problem("实况缺少动态视频。")}
                    receiver.finish()
                }
            }
            do {
                while try await group.next() != nil {}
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
    }
}
