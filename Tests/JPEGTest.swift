import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

func verifyJPEGPair() throws {
    let fm=FileManager.default
    let work=fm.temporaryDirectory.appendingPathComponent("TidePairTest-"+UUID().uuidString,isDirectory:true)
    try fm.createDirectory(at:work,withIntermediateDirectories:false)
    defer {try? fm.removeItem(at:work)}
    let cs=CGColorSpaceCreateDeviceRGB()
    let ctx=CGContext(data:nil,width:128,height:72,bitsPerComponent:8,bytesPerRow:512,space:cs,bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue)!
    for x in 0..<128 {
        ctx.setFillColor(red:CGFloat(x)/128,green:0.2,blue:0.4,alpha:1)
        ctx.fill(CGRect(x:x,y:0,width:1,height:72))
    }
    for progressive in [false,true] {
        let bytes=NSMutableData()
        let dest=CGImageDestinationCreateWithData(bytes,UTType.jpeg.identifier as CFString,1,nil)!
        var properties:[CFString:Any]=[kCGImagePropertyJFIFDictionary:[kCGImagePropertyJFIFIsProgressive:progressive]]
        if progressive {properties[kCGImagePropertyExifDictionary]=[kCGImagePropertyExifDateTimeOriginal:"2025:03:18 06:31:59"]}
        CGImageDestinationAddImage(dest,ctx.makeImage()!,properties as CFDictionary)
        precondition(CGImageDestinationFinalize(dest))
        let original=bytes as Data
        let id=UUID().uuidString
        let modified=try LiveJPEG.paired(original,id:id)
        let key=LiveJPEG.identifier(modified)
        guard key==id else{throw Problem("ImageIO cannot find the created pair identifier")}
        func stream(_ data:Data)->Data {
            let first=data.range(of:Data([255,218]))!.lowerBound
            return data.subdata(in:first..<data.count)
        }
        precondition(stream(original)==stream(modified))
        // Split the SOS marker exactly across a 64 KiB read boundary.
        let scan=original.range(of:Data([255,218]))!.lowerBound
        let padding=65535-scan-4
        precondition(padding>0)
        var staged=original
        var extra=Data([0xff,0xef,UInt8((padding+2)>>8),UInt8((padding+2)&255)])
        extra.append(Data(repeating:0,count:padding))
        staged.insert(contentsOf:extra,at:scan)
        let folder=work.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:folder,withIntermediateDirectories:false)
        let source=folder.appendingPathComponent("source.jpg")
        let output=folder.appendingPathComponent("pair.jpg")
        let again=folder.appendingPathComponent("existing.jpg")
        try staged.write(to:source)
        let identifier=try LiveJPEG.prepare(source,output:output)
        let streamed=try Data(contentsOf:output)
        precondition(LiveJPEG.identifier(streamed)==identifier && stream(streamed)==stream(original))
        let repeated=try LiveJPEG.prepare(output,output:again)
        precondition(repeated==identifier && fm.contentsEqual(atPath:output.path,andPath:again.path))
        let collision=try? LiveJPEG.prepare(source,output:again)
        let originalAfter=try Data(contentsOf:source)
        precondition(collision==nil && originalAfter==staged && fm.contentsEqual(atPath:output.path,andPath:again.path))
        let rejected=folder.appendingPathComponent("rejected.jpg")
        let damaged=folder.appendingPathComponent("bad.jpg")
        var invalid=original
        let frame=[UInt8(0xc0),0xc1,0xc2].compactMap{original.range(of:Data([0xff,$0]))?.lowerBound}.min()!
        invalid.replaceSubrange(frame+5..<frame+9,with:[0xff,0xff,0xff,0xff])
        let end=original.range(of:Data([0xff,0xd9]),options:.backwards)!.lowerBound
        for bytes in [invalid,Data(original.prefix(end))] {
            try bytes.write(to:damaged)
            let failed=try? LiveJPEG.prepare(damaged,output:rejected)
            let unchanged=try Data(contentsOf:damaged)
            precondition(failed==nil && !fm.fileExists(atPath:rejected.path) && unchanged==bytes)
        }
        if progressive {
            let src=CGImageSourceCreateWithData(modified as CFData,nil)!
            let meta=CGImageSourceCopyPropertiesAtIndex(src,0,nil) as! [CFString:Any]
            let exif=meta[kCGImagePropertyExifDictionary] as! [CFString:Any]
            precondition(exif[kCGImagePropertyExifDateTimeOriginal] as? String == "2025:03:18 06:31:59")
        }
    }
    print("PASS: Apple ImageIO reads the new Live identifier, EXIF and JPEG scans preserved")
    print("PASS: streamed JPEG marker boundary, existing Live ID, oversized dimensions, truncated scan and staging collision")
}
