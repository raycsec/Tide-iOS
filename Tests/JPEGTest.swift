import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

func verifyJPEGPair() throws {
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
        if progressive {
            let src=CGImageSourceCreateWithData(modified as CFData,nil)!
            let meta=CGImageSourceCopyPropertiesAtIndex(src,0,nil) as! [CFString:Any]
            let exif=meta[kCGImagePropertyExifDictionary] as! [CFString:Any]
            precondition(exif[kCGImagePropertyExifDateTimeOriginal] as? String == "2025:03:18 06:31:59")
        }
    }
    print("PASS: Apple ImageIO reads the new Live identifier, EXIF and JPEG scans preserved")
}
