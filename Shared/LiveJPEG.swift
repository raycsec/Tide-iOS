import Foundation
import ImageIO

// Replace only the EXIF directory used by a paired still, never its JPEG image stream.
// Original EXIF offsets remain valid because new directories are appended to the TIFF.
enum LiveJPEG {
    private static let invalid=Problem("不能写入实况封面。")
    private static let signature=Data([0x45,0x78,0x69,0x66,0,0])
    private static func u16(_ n:Int,little:Bool=false)->[UInt8] {
        let lo=UInt8(truncatingIfNeeded:n),hi=UInt8(truncatingIfNeeded:n>>8)
        return little ? [lo,hi]:[hi,lo]
    }
    private static func u32(_ n:Int,little:Bool=false)->[UInt8] {
        let lo=u16(n,little:little),hi=u16(n>>16,little:little)
        return little ? lo+hi:hi+lo
    }
    private static func maker(_ identifier:String)->[UInt8] {
        let value=Array(identifier.utf8)+[UInt8(0)]
        var note=Array("Apple iOS".utf8)+[0,0,1,77,77]
        note += u16(1)
        note += u16(17)+u16(2)+u32(value.count)
        note += u32(32)+u32(0)
        note += value
        return note
    }
    private static func metadata(_ old:Data?,identifier:String)throws->Data {
        var tiff=old.map{Array($0.dropFirst(6))} ?? [77,77,0,42,0,0,0,0]
        guard tiff.count>=8 else{throw invalid}
        let little=tiff[0]==73
        guard (little && tiff[1]==73) || (tiff[0]==77 && tiff[1]==77) else{throw invalid}
        func number(_ pos:Int,_ size:Int)->Int {
            var result=0
            for i in 0..<size {result=(result<<8)|Int(tiff[pos+(little ? size-i-1:i)])}
            return result
        }
        guard number(2,2)==42 else{throw invalid}
        struct Directory {
            var fields:[Int:[UInt8]]=[:]
            var next=0
            var child=0
        }
        func parse(_ offset:Int)throws->Directory {
            var d=Directory()
            if offset==0 {return d}
            guard offset>=8,offset+2<=tiff.count else{throw invalid}
            let count=number(offset,2)
            guard offset+2+count*12+4<=tiff.count else{throw invalid}
            for i in 0..<count {
                let base=offset+2+12*i
                let tag=number(base,2)
                d.fields[tag]=Array(tiff[base..<base+12])
                if tag==0x8769 {d.child=number(base+8,4)}
            }
            d.next=number(offset+2+12*count,4)
            return d
        }
        var main=try parse(number(4,4))
        var details=try parse(main.child)
        func writeDirectory(_ d:Directory)->Int {
            if tiff.count%2==1 {tiff.append(0)}
            let offset=tiff.count
            tiff+=u16(d.fields.count,little:little)
            for tag in d.fields.keys.sorted(){tiff += d.fields[tag] ?? []}
            tiff+=u32(d.next,little:little)
            return offset
        }
        func entry(_ tag:Int,_ type:Int,_ count:Int,_ offset:Int)->[UInt8] {
            var record=u16(tag,little:little)+u16(type,little:little)
            record+=u32(count,little:little)
            record+=u32(offset,little:little)
            return record
        }
        if tiff.count%2==1 {tiff.append(0)}
        let content=maker(identifier)
        details.fields[0x927c]=entry(0x927c,7,content.count,tiff.count)
        tiff+=content
        let detailOffset=writeDirectory(details)
        main.fields[0x8769]=entry(0x8769,4,1,detailOffset)
        let mainOffset=writeDirectory(main)
        tiff.replaceSubrange(4..<8,with:u32(mainOffset,little:little))
        guard tiff.count+8<=65535 else{throw invalid}
        return signature+Data(tiff)
    }
    private static let fileLimit = 512 * 1024 * 1024
    private static let headerLimit = 4 * 1024 * 1024
    private static let chunkSize = 256 * 1024

    private static func validCanvas(width:Int,height:Int)->Bool {
        (1...32768).contains(width) && (1...32768).contains(height) && width <= 160_000_000/height
    }

    private struct Layout {
        let segment:Range<Int>
        let entropyStart:Int
    }

    /// Parse each complete marker once. A segment, its length bytes and the
    /// frame header may all straddle read boundaries. Never decode pixels.
    private struct Header {
        private var offset=2
        private var insert=2
        private var segment:Range<Int>?
        private var frameChannels=0

        mutating func locate(in data:Data)throws->Layout? {
            guard data.startIndex==0 else{throw invalid}
            guard data.count>=2 else{return nil}
            guard data[0]==255,data[1]==216 else{throw Problem("该格式无法无损配对，原件已保留。")}
            let available=min(data.count,headerLimit)
            while offset+4<=available {
                let p=offset
                guard data[p]==255 else{throw invalid}
                let marker=data[p+1]
                if marker==255 {offset+=1;continue}
                guard marker != 0,marker != 1,!(208...217).contains(marker) else{throw invalid}
                let length=Int(data[p+2])*256+Int(data[p+3])
                let end=p+2+length
                guard length>=2,end<=headerLimit else{throw invalid}
                guard end<=available else{return nil}
                switch marker {
                case 0xc0...0xc3,0xc5...0xc7,0xc9...0xcb,0xcd...0xcf:
                    guard frameChannels==0,length>=11 else{throw invalid}
                    let height=Int(data[p+5])*256+Int(data[p+6])
                    let width=Int(data[p+7])*256+Int(data[p+8])
                    let channels=Int(data[p+9])
                    guard (1...4).contains(channels),length==8+3*channels,
                          validCanvas(width:width,height:height) else{throw invalid}
                    frameChannels=channels
                case 0xda:
                    guard length>=8,Int(data[p+4])<=frameChannels,
                          length==6+2*Int(data[p+4]) else{throw invalid}
                    return Layout(segment:segment ?? (insert..<insert),entropyStart:end)
                case 0xe0 where p==2:insert=end
                case 0xe1 where data[(p+4)..<end].starts(with:signature):
                    guard segment==nil else{throw invalid}
                    segment=p..<end
                default:break
                }
                offset=end
            }
            return nil
        }
    }

    private static func replacement(_ data:Data,segment:Range<Int>,id:String)throws->Data {
        let previous=segment.isEmpty ? nil:data.subdata(in:segment.lowerBound+4..<segment.upperBound)
        let exif=try metadata(previous,identifier:id)
        return Data([0xff,0xe1]+u16(exif.count+2))+exif
    }
    private struct EndMarker {
        private static let marker=Data([0xff,0xd9])
        private var split=false
        private(set) var found=false
        mutating func inspect(_ bytes:Data) {
            guard !found,!bytes.isEmpty else{return}
            found=(split && bytes.first==0xd9) || bytes.range(of:Self.marker) != nil
            split=bytes.last==0xff
        }
    }

    /// In-memory helper for small fixtures. On-device pairing always uses
    /// prepare(_:output:) and never allocates a second full-size JPEG.
    static func paired(_ source:Data,id:String)throws->Data {
        var header=Header()
        guard source.count<=8*1024*1024,UUID(uuidString:id) != nil,
              let original=try header.locate(in:source) else{throw invalid}
        var end=EndMarker()
        end.inspect(source[original.entropyStart...])
        guard end.found else{throw invalid}
        var copy=source
        copy.replaceSubrange(original.segment,with:try replacement(source,segment:original.segment,id:id))
        return copy
    }
    private static func identifier(in source:CGImageSource?)->String? {
        guard let source,
              let props=CGImageSourceCopyPropertiesAtIndex(source,0,[kCGImageSourceShouldCache:false] as CFDictionary) as? [CFString:Any],
              let width=props[kCGImagePropertyPixelWidth] as? NSNumber,
              let height=props[kCGImagePropertyPixelHeight] as? NSNumber,
              validCanvas(width:width.intValue,height:height.intValue),
              let maker=props[kCGImagePropertyMakerAppleDictionary] as? [String:Any] else{return nil}
        return maker["17"] as? String
    }
    static func identifier(_ data:Data)->String? {
        identifier(in:CGImageSourceCreateWithData(data as CFData,[kCGImageSourceShouldCache:false] as CFDictionary))
    }
    private static func identifier(at file:URL)->String? {
        identifier(in:CGImageSourceCreateWithURL(file as CFURL,[kCGImageSourceShouldCache:false] as CFDictionary))
    }

    /// The caller supplies a private staging URL. Never truncate an existing
    /// file, including an alias to the input. Only the EXIF segment changes.
    static func prepare(_ source:URL,output:URL)throws->String {
        try Task.checkCancellation()
        let fm=FileManager.default
        guard source.isFileURL,output.isFileURL,source.standardizedFileURL != output.standardizedFileURL,
              let attributes=try? fm.attributesOfItem(atPath:source.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let count=(attributes[.size] as? NSNumber)?.intValue,(4...fileLimit).contains(count)
        else{throw invalid}
        let input=try FileHandle(forReadingFrom:source)
        defer {try? input.close()}
        var prefix=Data(),header=Header(),layout:Layout?
        let budget=min(count,headerLimit)
        while prefix.count<budget {
            try Task.checkCancellation()
            guard let block=try input.read(upToCount:min(65536,budget-prefix.count)),!block.isEmpty else{throw invalid}
            prefix.append(block)
            // A native HEIC still with an Apple Live ID only needs copying.
            if prefix.count>=2 && !prefix.starts(with:[255,216]) {break}
            if let found=try header.locate(in:prefix) {layout=found;break}
        }
        let jpeg=prefix.starts(with:[255,216])
        if jpeg && layout==nil {throw invalid}
        var end=EndMarker()
        if let layout {end.inspect(prefix[layout.entropyStart...])}
        let existing=identifier(at:source).flatMap{UUID(uuidString:$0)==nil ? nil:$0}
        let id=existing ?? UUID().uuidString
        if existing==nil && !jpeg {throw Problem("该格式无法无损配对，原件已保留。")}
        try Task.checkCancellation()
        try Data().write(to:output,options:.withoutOverwriting)
        var complete=false
        defer {if !complete {try? fm.removeItem(at:output)}}
        let writer=try FileHandle(forWritingTo:output)
        var closed=false
        defer {if !closed {try? writer.close()}}
        if let layout,existing==nil {
            let segment=layout.segment
            let exif=try replacement(prefix,segment:segment,id:id)
            try writer.write(contentsOf:prefix[..<segment.lowerBound])
            try writer.write(contentsOf:exif)
            try writer.write(contentsOf:prefix[segment.upperBound...])
        }else{
            try writer.write(contentsOf:prefix)
        }
        var remaining=count-prefix.count
        while remaining>0 {
            try Task.checkCancellation()
            guard let block=try input.read(upToCount:min(remaining,chunkSize)),!block.isEmpty else{throw invalid}
            if jpeg {end.inspect(block)}
            try writer.write(contentsOf:block)
            remaining-=block.count
        }
        try writer.close()
        closed=true
        try Task.checkCancellation()
        guard !jpeg || end.found,try input.read(upToCount:1)?.isEmpty != false,identifier(at:output)==id else{throw invalid}
        complete=true
        return id
    }
}

