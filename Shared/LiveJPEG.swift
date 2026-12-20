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
    private static func locate(_ data:Data)throws->(segment:Range<Int>,scan:Int) {
        guard data.count>=4,data[0]==255,data[1]==216 else{throw Problem("该格式无法无损配对，原件已保留。")}
        var p=2,insert=2
        var segment:Range<Int>?
        while p+4<=data.count {
            guard data[p]==255 else{throw invalid}
            let marker=data[p+1]
            if marker==255 {p+=1;continue}
            if marker==218 {return (segment ?? (insert..<insert),p)}
            let length=Int(data[p+2])*256+Int(data[p+3])
            let end=p+2+length
            guard length>=2,end<=data.count else{throw invalid}
            if marker==224 && p==2 {insert=end}
            if marker==225 && data[(p+4)..<end].starts(with:signature) {
                guard segment==nil else{throw invalid}
                segment=p..<end
            }
            p=end
        }
        throw invalid
    }
    static func paired(_ source:Data,id:String)throws->Data {
        guard UUID(uuidString:id) != nil else{throw invalid}
        let original=try locate(source)
        let segment=original.segment
        let previous=segment.isEmpty ? nil:source.subdata(in:segment.lowerBound+4..<segment.upperBound)
        let exif=try metadata(previous,identifier:id)
        var copy=Data()
        copy.reserveCapacity(source.count+exif.count+4)
        copy.append(source.prefix(segment.lowerBound))
        copy.append(contentsOf:[0xff,0xe1]+u16(exif.count+2))
        copy.append(exif)
        copy.append(source[segment.upperBound...])
        let changed=try locate(copy)
        guard source[original.scan...].elementsEqual(copy[changed.scan...]) else{throw invalid}
        return copy
    }
    static func identifier(_ data:Data)->String? {
        guard let src=CGImageSourceCreateWithData(data as CFData,nil),
              let props=CGImageSourceCopyPropertiesAtIndex(src,0,nil) as? [CFString:Any],
              let maker=props[kCGImagePropertyMakerAppleDictionary] as? [String:Any] else{return nil}
        return maker["17"] as? String
    }
    static func prepare(_ source:URL,output:URL)throws->String {
        let data=try Data(contentsOf:source,options:.mappedIfSafe)
        if let existing=identifier(data),UUID(uuidString:existing) != nil {
            try FileManager.default.copyItem(at:source,to:output)
            return existing
        }
        let uuid=UUID().uuidString
        let copy=try paired(data,id:uuid)
        guard identifier(copy)==uuid else{throw invalid}
        try copy.write(to:output,options:.atomic)
        return uuid
    }
}
