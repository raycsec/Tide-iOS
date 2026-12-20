#if DEBUG && targetEnvironment(simulator)
import Foundation
import AVFoundation
import Photos
import UIKit
import CoreImage

@MainActor enum SimulatorProbe {
    static func example() -> Post {
        let file=URL.temporaryDirectory.appendingPathComponent("test-photo.jpg")
        let format=UIGraphicsImageRendererFormat()
        format.scale=1
        let cg=UIGraphicsImageRenderer(size:CGSize(width:1080,height:1440),format:format)
        let data=cg.jpegData(withCompressionQuality:0.94){ctx in
            let g=ctx.cgContext
            let colors=[UIColor.systemIndigo.cgColor,UIColor.systemPink.cgColor,UIColor.systemOrange.cgColor]
            let gradient=CGGradient(colorsSpace:CGColorSpaceCreateDeviceRGB(),colors:colors as CFArray,locations:[0,0.6,1])!
            g.drawLinearGradient(gradient,start:.zero,end:CGPoint(x:480,y:1440),options:[.drawsAfterEndLocation])
            UIColor.white.withAlphaComponent(0.9).setFill()
            g.fillEllipse(in:CGRect(x:340,y:530,width:400,height:400))
            for index in 0..<3 {
                UIColor(red:0.12,green:0.08,blue:0.30,alpha:0.3+CGFloat(index)*0.18).setFill()
                let path=UIBezierPath()
                let y:CGFloat=900+CGFloat(index)*120
                path.move(to:CGPoint(x:0,y:y))
                path.addCurve(to:CGPoint(x:1080,y:y-120),controlPoint1:CGPoint(x:500,y:y-310),controlPoint2:CGPoint(x:590,y:y+210))
                path.addLine(to:CGPoint(x:1080,y:1440));path.addLine(to:CGPoint(x:0,y:1440));path.fill()
            }
        }
        try? data.write(to:file)
        return Post(source:URL(string:"https://example.org/photo")!,site:.web,title:"Sunset · 01",images:[Resource(kind:.image,urls:[file],w:1080,h:1440)])
    }
    static func run() async {
        let remote=URL(string:"https://raw.githubusercontent.com/github/explore/main/topics/swift/swift.png")!
        let request=Resource(kind:.image,urls:[remote])
        let queue=Transfers.shared
        let ids=queue.enqueue([request],post:Post(source:remote,site:.web,title:"图像下载测试"),album:false,retries:1)
        var lines=[String]()
        do {
            var item=Transfer(title:"实况测试",site:.web,asset:Resource(kind:.live,urls:[]),album:true,retries:0)
            item.fileExt="jpg"
            item.write()
            defer {try? FileManager.default.removeItem(at:item.folder)}
            let format=UIGraphicsImageRendererFormat()
            format.scale=1
            let jpg=UIGraphicsImageRenderer(size:CGSize(width:640,height:480),format:format).jpegData(withCompressionQuality:0.97){c in
                UIColor.systemTeal.setFill();c.fill(CGRect(x:0,y:0,width:640,height:480))
            }
            try jpg.write(to:item.primary)
            try await movie(item.secondary)
            try await Library.pair(item.primary,motion:item.secondary,output:item.resultURL,video:item.file("paired.mov"))
            let paired=try Data(contentsOf:item.resultURL)
            let marker=Data([255,218])
            guard let a=jpg.range(of:marker),let b=paired.range(of:marker),jpg[a.lowerBound...].elementsEqual(paired[b.lowerBound...]),
                  LiveJPEG.identifier(paired) != nil else {throw Problem("JPEG payload mismatch")}
            lines.append("Original JPEG scan verified byte-for-byte")
            let asset=AVURLAsset(url:item.file("paired.mov"))
            let metadata=try await asset.loadTracks(withMediaType:.metadata)
            guard !metadata.isEmpty else {throw Problem("Missing still-image-time track")}
            lines.append("Live Photo JPEG + MOV timed metadata OK")
            try await Library.add(item)
            lines.append("PhotoKit accepted paired resource")
        } catch {lines.append("Pair error "+String(describing:error))}
        for _ in 0..<40 {
            if let row=queue.rows.first(where:{ids.contains($0.id)}), !row.active {break}
            try? await Task.sleep(nanoseconds:400_000_000)
        }
        if let row=queue.rows.first(where:{ids.contains($0.id)}) {lines.append("Background URLSession "+row.phase.rawValue+" "+row.message)}
        try? (lines.joined(separator:"\n")+"\n").write(to:URL.documentsDirectory.appendingPathComponent("res.txt"),atomically:true,encoding:.utf8)
    }
    static func movie(_ file:URL) async throws {
        let writer=try AVAssetWriter(url:file,fileType:.mp4)
        let input=AVAssetWriterInput(mediaType:.video,outputSettings:[AVVideoCodecKey:AVVideoCodecType.h264,AVVideoWidthKey:640,AVVideoHeightKey:480])
        let attributes:[String:Any]=[kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA,kCVPixelBufferWidthKey as String:640,kCVPixelBufferHeightKey as String:480]
        let pix=AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:input,sourcePixelBufferAttributes:attributes)
        writer.add(input)
        guard writer.startWriting() else{throw Problem("Cannot prepare simulator movie")}
        writer.startSession(atSourceTime:.zero)
        let ctx=CIContext(options:[.useSoftwareRenderer:true])
        for i in 0..<60 {
            while !input.isReadyForMoreMediaData {try await Task.sleep(nanoseconds:5_000_000)}
            var pixel:CVPixelBuffer?
            guard let pool=pix.pixelBufferPool,CVPixelBufferPoolCreatePixelBuffer(nil,pool,&pixel)==0,let pixel=pixel else{throw Problem("Cannot allocate test frame")}
            let color=CIColor(red:CGFloat(i)/90.0,green:0.6,blue:0.8)
            ctx.render(CIImage(color:color).cropped(to:CGRect(x:0,y:0,width:640,height:480)),to:pixel)
            guard pix.append(pixel,withPresentationTime:CMTime(value:Int64(i),timescale:30)) else {throw Problem("Frame append failed")}
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else{throw Problem("Test movie failed")}
    }
}
#endif
