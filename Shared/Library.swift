import Foundation
@preconcurrency import AVFoundation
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
        try await PHPhotoLibrary.shared().performChanges {
            let create=PHAssetCreationRequest.forAsset()
            create.addResource(with:item.asset.kind == .video ? .video:.photo,fileURL:main,options:nil)
            if item.asset.kind == .live {
                create.addResource(with:.pairedVideo,fileURL:item.file("paired.mov"),options:nil)
            }
        }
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
        let id=UUID().uuidString
        try? FileManager.default.removeItem(at:output)
        try? FileManager.default.removeItem(at:video)
        guard let src=CGImageSourceCreateWithURL(photo as CFURL,nil),
              let dest=CGImageDestinationCreateWithURL(output as CFURL,UTType.jpeg.identifier as CFString,1,nil) else {throw Problem("实况封面无法解码。")}
        let properties:[CFString:Any]=[kCGImagePropertyMakerAppleDictionary:["17":id],kCGImageDestinationLossyCompressionQuality:1.0]
        CGImageDestinationAddImageFromSource(dest,src,0,properties as CFDictionary)
        guard CGImageDestinationFinalize(dest) else{throw Problem("不能写入实况封面。")}
        let asset=AVURLAsset(url:motion)
        let duration=try await asset.load(.duration)
        let tracks=try await asset.load(.tracks)
        guard tracks.contains(where:{$0.mediaType == .video}),duration.seconds>0 else{throw Problem("实况缺少动态视频。")}
        let reader=try AVAssetReader(asset:asset)
        let writer=try AVAssetWriter(outputURL:video,fileType:.mov)
        let marker=AVMutableMetadataItem()
        marker.identifier = .quickTimeMetadataContentIdentifier
        marker.value=id as NSString
        marker.dataType=kCMMetadataBaseDataType_UTF8 as String
        writer.metadata=[marker]
        var pipes:[(AVAssetReaderTrackOutput,AVAssetWriterInput)]=[]
        for t in tracks where t.mediaType == .video || t.mediaType == .audio {
            guard let hint=try await t.load(.formatDescriptions).first else {continue}
            let from=AVAssetReaderTrackOutput(track:t,outputSettings:nil)
            let to=AVAssetWriterInput(mediaType:t.mediaType,outputSettings:nil,sourceFormatHint:hint)
            if t.mediaType == .video {to.transform=try await t.load(.preferredTransform)}
            guard reader.canAdd(from),writer.canAdd(to) else{throw Problem("动态视频格式不兼容，原件已保留。")}
            reader.add(from);writer.add(to);pipes.append((from,to))
        }
        guard !pipes.isEmpty else{throw Problem("实况视频没有可读取的轨道。")}
        let name="com.apple.quicktime.still-image-time"
        let fields:[String:Any]=[kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String:"mdta/"+name,
                                 kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String:kCMMetadataBaseDataType_SInt8 as String]
        var format:CMFormatDescription?
        let status=CMMetadataFormatDescriptionCreateWithMetadataSpecifications(allocator:kCFAllocatorDefault,metadataType:kCMMetadataFormatType_Boxed,metadataSpecifications:[fields] as CFArray,formatDescriptionOut:&format)
        guard status==noErr,let format=format else{throw Problem("无法建立实况时间标记。")}
        let meta=AVAssetWriterInput(mediaType:.metadata,outputSettings:nil,sourceFormatHint:format)
        let adaptor=AVAssetWriterInputMetadataAdaptor(assetWriterInput:meta)
        guard writer.canAdd(meta) else{throw Problem("不能写入实况时间标记。")}
        writer.add(meta)
        guard reader.startReading(),writer.startWriting() else{throw Problem("无法读取动态视频。")}
        writer.startSession(atSourceTime:.zero)
        let still=AVMutableMetadataItem()
        still.keySpace = .quickTimeMetadata
        still.key=name as NSString
        still.value=NSNumber(value:Int8(0))
        still.dataType=kCMMetadataBaseDataType_SInt8 as String
        let time=CMTime(seconds:duration.seconds/2,preferredTimescale:600)
        let range=CMTimeRange(start:time,duration:CMTime(value:1,timescale:30))
        guard adaptor.append(AVTimedMetadataGroup(items:[still],timeRange:range)) else{
            writer.cancelWriting();reader.cancelReading();throw Problem("实况标记写入失败。")
        }
        meta.markAsFinished()
        try await withCheckedThrowingContinuation { (done:CheckedContinuation<Void,Error>) in
            let queue=DispatchQueue(label:"app.raycsec.tide.pair")
            let group=DispatchGroup()
            for (input,output) in pipes {
                group.enter()
                var ended=false
                output.requestMediaDataWhenReady(on:queue) {
                    guard !ended else{return}
                    while output.isReadyForMoreMediaData {
                        guard let sample=input.copyNextSampleBuffer(),output.append(sample) else{
                            ended=true;output.markAsFinished();group.leave();return
                        }
                    }
                }
            }
            group.notify(queue:queue) {
                if reader.status == .failed || writer.status == .failed {
                    writer.cancelWriting()
                    done.resume(throwing:Problem("合成实况失败，原件已保留。"));return
                }
                writer.finishWriting {
                    if writer.status == .completed {done.resume()}
                    else {done.resume(throwing:writer.error ?? Problem("实况视频写入失败。"))}
                }
            }
        }
    }
}
